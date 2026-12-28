const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const pcm = @import("pcm.zig");
const planner = @import("planner.zig");
const track_mod = @import("track.zig");
const Engine = @import("engine.zig").Engine;
const Spec = @import("engine.zig").Spec;
const pcm_store = @import("pcm_store.zig");
const Store = pcm_store.Store;
const PcmSource = pcm_store.PcmSource;
const CloudStore = @import("cloud_store.zig").CloudStore;
const MixLog = @import("mix_log.zig").MixLog;
const models = @import("models.zig");
const tm = @import("transition_manager.zig");
const MixChance = @import("mix_chance.zig").MixChance;

pub const max_skips = 2;

pub const lookahead_items = 2;
pub const announce_frames: u64 = 20 * pcm.rate;
pub const restart_threshold: u64 = 3 * pcm.rate;
pub const seek_step: u64 = 10 * pcm.rate;

pub const Repeat = enum {
    off,
    all,
    one,

    pub fn next(self: Repeat) Repeat {
        return switch (self) {
            .off => .all,
            .all => .one,
            .one => .off,
        };
    }
};

pub const CloudRef = struct {
    store: *CloudStore,
    slug: []u8,
};

pub const Item = struct {
    id: []u8,
    path: []u8,
    title: []u8,
    artist: []u8,
    source: ?*PcmSource = null,
    reported: bool = false,
    cloud: ?CloudRef = null,
    info: ?models.SongInfo = null,
    genres: []const models.CloudTag = &.{},
    labels: []const models.CloudTag = &.{},
    meta: ?*std.heap.ArenaAllocator = null,
};

fn freeMeta(gpa: Allocator, it: *Item) void {
    if (it.meta) |m| {
        m.deinit();
        gpa.destroy(m);
    }
}

pub fn setMeta(gpa: Allocator, it: *Item, genres: []const models.CloudTag, labels: []const models.CloudTag, info: ?models.SongInfo) !void {
    freeMeta(gpa, it);
    it.meta = null;
    const m = try gpa.create(std.heap.ArenaAllocator);
    m.* = std.heap.ArenaAllocator.init(gpa);
    errdefer {
        m.deinit();
        gpa.destroy(m);
    }
    const a = m.allocator();
    const g = try a.alloc(models.CloudTag, genres.len);
    for (genres, g) |src, *dst| dst.* = .{ .name = try a.dupe(u8, src.name), .color = src.color, .font_color = src.font_color };
    const l = try a.alloc(models.CloudTag, labels.len);
    for (labels, l) |src, *dst| dst.* = .{ .name = try a.dupe(u8, src.name), .color = src.color, .font_color = src.font_color };
    it.genres = g;
    it.labels = l;
    it.info = if (info) |i| try @import("mix_transition.zig").dupeInfoInto(a, i) else null;
    it.meta = m;
}

fn cloudFetch(ctx: ?*anyopaque) anyerror!void {
    const item: *Item = @ptrCast(@alignCast(ctx.?));
    const c = item.cloud.?;
    var res = try c.store.fetch(c.slug, item.title);
    if (res.info) |*i| i.deinit();
}

pub const Event = union(enum) {
    song_changed: usize,
    load_failed: usize,
    finished,
};

const Kind = enum { full, head, clip };

const TagInfo = struct {
    item: *Item,
    kind: Kind,
    tr: ?planner.Transition = null,
    to: ?*Item = null,
    start: u64 = 0,
};

pub const MixStage = struct {
    playing: bool,
    until_frames: u64,
    elapsed_frames: u64 = 0,
    total_frames: u64 = 0,
    strategy: ?[]const u8,
    to_title: []const u8,
};

pub const NextChange = struct {
    status: ?tm.Status,
    strategy: ?[]const u8,
    by_ai: bool,
    has_decision: bool,
    chance_blocked: bool,
};

pub const State = struct {
    index: usize,
    count: usize,
    position: u64,
    duration: ?u64,
    playing: bool,
    buffering: bool,
    shuffle: bool,
    repeat: Repeat,
    finished: bool,
};

pub const Player = struct {
    gpa: Allocator,
    io: Io,
    store: *Store,
    engine: *Engine,
    original: std.ArrayList(*Item) = .empty,
    queue: std.ArrayList(*Item) = .empty,
    index: usize = 0,
    shuffle: bool = false,
    repeat: Repeat = .off,
    rng: std.Random.DefaultPrng,
    tags: std.AutoHashMapUnmanaged(u64, TagInfo) = .empty,
    mixer: ?*tm.Manager = null,
    chance: ?*MixChance = null,
    mix_on: bool = false,
    seen_version: u64 = 0,
    shown_key: ?struct { u64, bool } = null,
    last_drawn: ?*Item = null,
    playing_clip: bool = false,
    audible: ?TagInfo = null,
    jump_t: ?Io.Timestamp = null,
    buf_t: ?Io.Timestamp = null,
    audible_frame: u64 = 0,
    next_tag: u64 = 1,
    position: u64 = 0,
    playing: bool = false,
    buffering: bool = false,
    finished: bool = false,
    started: bool = false,
    dirty: bool = false,
    last_replanned: ?u64 = null,
    events: std.ArrayList(Event) = .empty,
    skips: usize = 0,
    log: ?*MixLog = null,

    pub fn init(gpa: Allocator, io: Io, store: *Store, engine: *Engine) Player {
        var seed: [8]u8 = undefined;
        io.random(&seed);
        return .{
            .gpa = gpa,
            .io = io,
            .store = store,
            .engine = engine,
            .rng = std.Random.DefaultPrng.init(std.mem.readInt(u64, &seed, .little)),
        };
    }

    pub fn deinit(self: *Player) void {
        self.store.shutdown();
        for (self.original.items) |it| self.freeItem(it);
        self.original.deinit(self.gpa);
        self.queue.deinit(self.gpa);
        self.tags.deinit(self.gpa);
        self.events.deinit(self.gpa);
    }

    pub fn destroyItem(gpa: Allocator, it: *Item) void {
        gpa.free(it.id);
        gpa.free(it.path);
        gpa.free(it.title);
        gpa.free(it.artist);
        if (it.cloud) |c| gpa.free(c.slug);
        freeMeta(gpa, it);
        gpa.destroy(it);
    }

    pub fn freeItemPublic(self: *Player, it: *Item) void {
        self.freeItem(it);
    }

    fn freeItem(self: *Player, it: *Item) void {
        self.gpa.free(it.id);
        self.gpa.free(it.path);
        self.gpa.free(it.title);
        self.gpa.free(it.artist);
        if (it.cloud) |c| self.gpa.free(c.slug);
        freeMeta(self.gpa, it);
        self.gpa.destroy(it);
    }

    /// A Mixpla song; its file is loaded when it is needed.
    pub fn makeCloudItem(gpa: Allocator, store: *CloudStore, slug: []const u8, title: []const u8, artist: []const u8) !*Item {
        const it = try gpa.create(Item);
        errdefer gpa.destroy(it);
        const id = try store.trackIdOf(slug);
        errdefer gpa.free(id);
        const path = try store.pathOf(id);
        errdefer gpa.free(path);
        const t = try gpa.dupe(u8, if (title.len == 0) slug else title);
        errdefer gpa.free(t);
        const a = try gpa.dupe(u8, artist);
        errdefer gpa.free(a);
        const sl = try gpa.dupe(u8, slug);
        it.* = .{ .id = id, .path = path, .title = t, .artist = a, .cloud = .{ .store = store, .slug = sl } };
        return it;
    }

    fn isLocal(item: *Item) bool {
        if (item.source) |s| if (s.hasFailed()) return false;
        if (item.cloud) |c| return !c.store.missing(item.id);
        return true;
    }

    fn failed(item: *Item) bool {
        if (item.source) |s| return s.hasFailed();
        return false;
    }

    /// What plays after `i`, skipping songs that could not be loaded; after
    /// `max_skips` in a row, one that is already on the machine is preferred.
    fn playableAfter(self: *Player, i: usize) ?usize {
        var k = self.after(i) orelse return null;
        var steps: usize = 0;
        while (failed(self.queue.items[k]) and steps < self.queue.items.len) : (steps += 1) {
            k = self.after(k) orelse return null;
        }
        if (self.skips >= max_skips and !isLocal(self.queue.items[k])) {
            var j = k;
            var n: usize = 0;
            while (n < self.queue.items.len) : (n += 1) {
                j = self.after(j) orelse break;
                if (j == k) break;
                if (!failed(self.queue.items[j]) and isLocal(self.queue.items[j])) return j;
            }
        }
        return k;
    }

    pub fn makeItem(gpa: Allocator, path: []const u8) !*Item {
        const it = try gpa.create(Item);
        errdefer gpa.destroy(it);
        const id = try track_mod.trackIdOf(gpa, path);
        errdefer gpa.free(id);
        const p = try gpa.dupe(u8, path);
        errdefer gpa.free(p);
        const base = std.fs.path.basename(path);
        const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |d| (if (d > 0) base[0..d] else base) else base;
        const title = try gpa.dupe(u8, stem);
        errdefer gpa.free(title);
        const artist = try gpa.dupe(u8, "");
        it.* = .{ .id = id, .path = p, .title = title, .artist = artist };
        return it;
    }

    /// Takes ownership of the items.
    pub fn setQueue(self: *Player, items: []const *Item, index: usize, autoplay: bool) !void {
        for (self.original.items) |it| self.freeItem(it);
        self.original.clearRetainingCapacity();
        self.queue.clearRetainingCapacity();
        self.tags.clearRetainingCapacity();
        if (self.chance) |ch| ch.clear();
        self.last_drawn = null;
        try self.original.appendSlice(self.gpa, items);
        try self.queue.appendSlice(self.gpa, items);
        self.finished = false;
        var start = index;
        if (self.shuffle and index < items.len) {
            self.reshuffle(items[index]);
            start = 0;
        }
        try self.startAt(start, 0, autoplay);
    }

    /// Songs that arrive while the queue plays; takes ownership. With `before`
    /// they go in front of that item, else at the end.
    pub fn addItems(self: *Player, items: []const *Item, before: ?*Item) !void {
        try self.original.ensureUnusedCapacity(self.gpa, items.len);
        try self.queue.ensureUnusedCapacity(self.gpa, items.len);
        const upcoming = self.upcomingItems();
        const at = if (before) |b| std.mem.indexOfScalar(*Item, self.original.items, b).? else self.original.items.len;
        self.original.insertSliceAssumeCapacity(at, items);
        const cur = self.current();
        if (self.shuffle) {
            const batch = try self.gpa.dupe(*Item, items);
            defer self.gpa.free(batch);
            self.rng.random().shuffle(*Item, batch);
            for (batch) |it| {
                const lo = @min(self.queue.items.len, self.index + 2);
                const pos = self.rng.random().intRangeAtMost(usize, lo, self.queue.items.len);
                self.queue.insertAssumeCapacity(pos, it);
            }
        } else {
            const pos = if (before) |b| self.indexOf(b).? else self.queue.items.len;
            self.queue.insertSliceAssumeCapacity(pos, items);
        }
        if (cur) |c| self.index = self.indexOf(c).?;
        if (!self.finished and !std.meta.eql(upcoming, self.upcomingItems())) self.dirty = true;
    }

    fn upcomingItems(self: *const Player) [lookahead_items]?*Item {
        var out: [lookahead_items]?*Item = @splat(null);
        var i = self.index;
        for (&out) |*o| {
            i = self.after(i) orelse break;
            if (i >= self.queue.items.len) break;
            o.* = self.queue.items[i];
        }
        return out;
    }

    fn reshuffle(self: *Player, first: *Item) void {
        self.queue.clearRetainingCapacity();
        self.queue.appendAssumeCapacity(first);
        const rest_start = self.queue.items.len;
        for (self.original.items) |it| {
            if (it != first) self.queue.appendAssumeCapacity(it);
        }
        self.rng.random().shuffle(*Item, self.queue.items[rest_start..]);
    }

    pub fn after(self: *const Player, i: usize) ?usize {
        return switch (self.repeat) {
            .one => i,
            else => if (i + 1 < self.queue.items.len) i + 1 else if (self.repeat == .all and self.queue.items.len > 0) 0 else null,
        };
    }

    fn indexOf(self: *const Player, item: *Item) ?usize {
        for (self.queue.items, 0..) |q, i| if (q == item) return i;
        return null;
    }

    fn sourceOf(self: *Player, item: *Item) !*PcmSource {
        if (item.source) |s| {
            if (!s.hasFailed()) return s;
        }
        const fetch: ?pcm_store.Fetch = if (item.cloud != null) .{ .ctx = item, .run = cloudFetch } else null;
        const s = try self.store.acquireWith(item.id, item.path, fetch);
        item.source = s;
        return s;
    }

    fn clipSource(self: *Player, a: *Item, c: *Item) !*PcmSource {
        const m = self.mixer orelse return error.NoMixer;
        const t = m.lookup(a.id, c.id) orelse return error.NoMix;
        var idb: [700]u8 = undefined;
        const id = try std.fmt.bufPrint(&idb, "mix_{s}__{s}_{d}_{d}", .{ a.id, c.id, t.a_start_us, t.duration_us });
        return self.store.acquire(id, t.clip_path);
    }

    fn specsFor(self: *Player, segs: []const planner.Segment, out: *std.ArrayList(Spec)) !void {
        var r = segs.len;
        while (r > 0) {
            r -= 1;
            if (segs[r].clip == null) _ = try self.sourceOf(self.queue.items[segs[r].track_index]);
        }
        for (segs, 0..) |seg, k| {
            const item = self.queue.items[seg.track_index];
            var info: TagInfo = undefined;
            var src: *PcmSource = undefined;
            if (seg.clip) |t| {
                const to = self.queue.items[seg.to_index.?];
                src = try self.clipSource(item, to);
                info = .{ .item = item, .kind = .clip, .tr = t, .to = to };
            } else {
                src = try self.sourceOf(item);
                info = .{ .item = item, .kind = if (seg.end != null) .head else .full, .start = seg.start };
                if (seg.end != null and k + 1 < segs.len) {
                    info.tr = segs[k + 1].clip;
                    if (segs[k + 1].to_index) |ti| info.to = self.queue.items[ti];
                }
            }
            const tag = self.next_tag;
            self.next_tag += 1;
            try self.tags.put(self.gpa, tag, info);
            try out.append(self.gpa, .{ .source = src, .start = seg.start, .end = seg.end, .tag = tag });
        }
    }

    fn chain(self: *Player, first: usize, count: usize, out: *std.ArrayList(usize)) !void {
        var i = first;
        try out.append(self.gpa, i);
        while (out.items.len < count) {
            i = self.playableAfter(i) orelse break;
            try out.append(self.gpa, i);
        }
    }

    fn transitionFor(self: *Player, a: usize, c: usize) ?planner.Transition {
        if (!self.mix_on) return null;
        const m = self.mixer orelse return null;
        const ia = self.queue.items[a];
        const ic = self.queue.items[c];
        if (std.mem.eql(u8, ia.id, ic.id)) return null;
        const t = m.lookup(ia.id, ic.id) orelse return null;
        if (Io.Dir.cwd().statFile(self.io, t.clip_path, .{})) |_| {} else |_| {
            if (self.log) |l| l.add("Cannot read a piece of \"{s}\": the mix is gone", .{ia.title});
            m.drop(ia.id, ic.id);
            return null;
        }
        if (self.chance) |ch| {
            if (!ch.allows(ia.id, ia.title, ic.id, ic.title)) return null;
        }
        return .{ .a_start = t.aStartFrames(), .duration = t.durationFrames(), .c_resume = t.cResumeFrames() };
    }

    fn mixAfter(self: *const Player, i: usize) ?usize {
        const n = self.after(i) orelse return null;
        return if (n == i) null else n;
    }

    pub fn ensureTransitions(self: *Player) void {
        const m = self.mixer orelse return;
        if (!self.mix_on or self.queue.items.len == 0) return;
        var pairs: std.ArrayList([2]usize) = .empty;
        defer pairs.deinit(self.gpa);
        var k = self.index;
        var n: usize = 0;
        while (n < lookahead_items) : (n += 1) {
            const nx = self.mixAfter(k) orelse break;
            var dup = false;
            for (pairs.items) |p| if (p[0] == k and p[1] == nx) {
                dup = true;
            };
            if (dup) break;
            pairs.append(self.gpa, .{ k, nx }) catch return;
            k = nx;
        }
        var keep: std.ArrayList([2][]const u8) = .empty;
        defer keep.deinit(self.gpa);
        var wanted: std.ArrayList([2]usize) = .empty;
        defer wanted.deinit(self.gpa);
        for (pairs.items) |p| {
            const a = self.queue.items[p[0]];
            const c = self.queue.items[p[1]];
            if (self.chance) |ch| {
                if (!ch.allows(a.id, a.title, c.id, c.title)) continue;
            }
            keep.append(self.gpa, .{ a.id, c.id }) catch return;
            wanted.append(self.gpa, p) catch return;
        }
        m.keepOnly(keep.items);
        for (wanted.items) |p| {
            const a = self.queue.items[p[0]];
            const c = self.queue.items[p[1]];
            m.request(songOf(a), songOf(c));
        }
    }

    pub fn songOf(it: *Item) tm.Song {
        return .{ .id = it.id, .title = it.title, .path = it.path, .slug = if (it.cloud) |c| c.slug else null };
    }

    pub fn setMixing(self: *Player, on: bool) void {
        if (self.mix_on == on) return;
        self.mix_on = on;
        if (on) self.ensureTransitions() else if (self.mixer) |m| m.keepOnly(&.{});
        self.dirty = true;
    }

    pub fn mixStage(self: *Player) ?MixStage {
        if (!self.mix_on) return null;
        const ti = self.audible orelse return null;
        const tr = ti.tr orelse return null;
        const to = ti.to orelse return null;
        if (ti.kind == .full) return null;
        const m = self.mixer orelse return null;
        const strategy = if (m.lookup(ti.item.id, to.id)) |t| t.strategy else null;
        if (ti.kind == .clip) {
            return .{ .playing = true, .until_frames = 0, .elapsed_frames = @min(self.audible_frame, tr.duration), .total_frames = tr.duration, .strategy = strategy, .to_title = to.title };
        }
        const until = tr.a_start -| self.audible_frame;
        if (until > announce_frames) return null;
        return .{ .playing = false, .until_frames = until, .strategy = strategy, .to_title = to.title };
    }

    pub fn nextChange(self: *Player) ?NextChange {
        const m = self.mixer orelse return null;
        if (!self.mix_on) return null;
        const nx = self.mixAfter(self.index) orelse return null;
        const a = self.queue.items[self.index];
        const c = self.queue.items[nx];
        const st = m.status(a.id, c.id);
        const t = m.lookup(a.id, c.id);
        return .{
            .status = st,
            .strategy = if (t) |x| x.strategy else null,
            .by_ai = if (t) |x| x.byAi() else false,
            .has_decision = if (t) |x| x.decided_by != null else false,
            .chance_blocked = st == null,
        };
    }

    pub fn startAt(self: *Player, index: usize, pos: u64, play: bool) !void {
        if (self.queue.items.len == 0) return;
        var order: std.ArrayList(usize) = .empty;
        defer order.deinit(self.gpa);
        try self.chain(index, lookahead_items + 1, &order);
        const segs = try planner.planSegments(self.gpa, order.items, pos, self, transitionFor);
        defer self.gpa.free(segs);
        var specs: std.ArrayList(Spec) = .empty;
        defer specs.deinit(self.gpa);
        try self.specsFor(segs, &specs);
        try self.engine.playFrom(specs.items, play);
        self.index = index;
        self.position = pos;
        self.playing = play;
        self.finished = false;
        self.started = true;
        self.last_replanned = null;
        self.shown_key = null;
        self.jump_t = Io.Clock.awake.now(self.io);
        try self.events.append(self.gpa, .{ .song_changed = index });
        self.ensureTransitions();
    }

    fn replan(self: *Player) !void {
        var tries: usize = 0;
        while (tries < 3) : (tries += 1) {
            const snap = self.engine.snapshot();
            const lt = snap.last_taken orelse return;
            const info = self.tags.get(lt) orelse return;
            const idx = self.indexOf(info.item) orelse return;
            var specs: std.ArrayList(Spec) = .empty;
            defer specs.deinit(self.gpa);
            var done = false;
            switch (info.kind) {
                .full => if (snap.feeding) {
                    var order: std.ArrayList(usize) = .empty;
                    defer order.deinit(self.gpa);
                    try self.chain(idx, lookahead_items + 1, &order);
                    const planned = try planner.planSegments(self.gpa, order.items, snap.feed_offset, self, transitionFor);
                    defer self.gpa.free(planned);
                    try self.specsFor(planned[1..], &specs);
                    const new_end = planned[0].end;
                    if (try self.engine.retargetCurrent(lt, new_end, specs.items)) {
                        if (new_end != null and planned.len > 1) {
                            if (self.tags.getPtr(lt)) |p| {
                                p.kind = .head;
                                p.tr = planned[1].clip;
                                if (planned[1].to_index) |ti| p.to = self.queue.items[ti];
                            }
                        }
                        done = true;
                    }
                } else {
                    var order: std.ArrayList(usize) = .empty;
                    defer order.deinit(self.gpa);
                    if (self.playableAfter(idx)) |n| try self.chain(n, lookahead_items, &order);
                    const planned = try planner.planSegments(self.gpa, order.items, 0, self, transitionFor);
                    defer self.gpa.free(planned);
                    try self.specsFor(planned, &specs);
                    done = try self.engine.replaceAhead(lt, specs.items);
                },
                .head, .clip => {
                    const tr = info.tr orelse return;
                    const to = info.to orelse return;
                    const to_idx = self.indexOf(to) orelse return;
                    var order: std.ArrayList(usize) = .empty;
                    defer order.deinit(self.gpa);
                    try self.chain(to_idx, lookahead_items, &order);
                    const rest = try planner.planSegments(self.gpa, order.items, tr.c_resume, self, transitionFor);
                    defer self.gpa.free(rest);
                    var segs: std.ArrayList(planner.Segment) = .empty;
                    defer segs.deinit(self.gpa);
                    if (info.kind == .head) try segs.append(self.gpa, .{ .track_index = idx, .start = 0, .end = null, .clip = tr, .to_index = to_idx });
                    try segs.appendSlice(self.gpa, rest);
                    try self.specsFor(segs.items, &specs);
                    done = try self.engine.replaceAhead(lt, specs.items);
                },
            }
            if (done) {
                self.last_replanned = lt;
                self.dirty = false;
                return;
            }
        }
    }

    fn noteAudible(self: *Player, tag: u64, ti: TagInfo, item: *Item) void {
        if (self.shown_key) |k| if (k[0] == tag) return;
        self.shown_key = .{ tag, ti.kind == .clip };
        if (self.last_drawn) |prev| {
            if (prev != item) if (self.chance) |ch| ch.forgetFrom(prev.id);
        }
        self.last_drawn = item;
        const l = self.log orelse return;
        if (ti.kind == .clip) {
            var sb: [128]u8 = undefined;
            const strategy = if (self.mixer) |m| (if (m.lookup(ti.item.id, ti.to.?.id)) |t| t.strategy else null) else null;
            l.add("PLAYING MIX: \"{s}\" -> \"{s}\"{s}", .{ ti.item.title, ti.to.?.title, @import("mix_transition.zig").strategyNote(&sb, strategy) });
        } else {
            const nx = if (self.mixAfter(self.indexOf(item) orelse 0)) |n| self.queue.items[n].title else null;
            if (ti.start >= pcm.rate) {
                l.add("Playing \"{s}\" from {d}s, next: {s}{s}{s}", .{ item.title, ti.start / pcm.rate, if (nx != null) "\"" else "", nx orelse "none", if (nx != null) "\"" else "" });
            } else {
                l.add("Playing \"{s}\", next: {s}{s}{s}", .{ item.title, if (nx != null) "\"" else "", nx orelse "none", if (nx != null) "\"" else "" });
            }
        }
    }

    fn noteBuffering(self: *Player, now_buffering: bool) void {
        const l = self.log orelse return;
        const now = Io.Clock.awake.now(self.io);
        if (now_buffering and self.buf_t == null) {
            self.buf_t = now;
            const jumped = if (self.jump_t) |j| j.durationTo(now).toMilliseconds() < 3000 else false;
            const title: []const u8 = if (self.current()) |c| c.title else "";
            l.add("Buffering at \"{s}\" {d}s ({s})", .{ title, self.position / pcm.rate, if (jumped) "after a jump: next, previous, seek or start" else "during playback" });
        } else if (!now_buffering) {
            if (self.buf_t) |t0| {
                const ms = t0.durationTo(now).toMilliseconds();
                l.add("Buffering over after {d}.{d} s", .{ @divFloor(ms, 1000), @divFloor(@mod(ms, 1000), 100) });
                self.buf_t = null;
            }
        }
    }

    pub fn tick(self: *Player) !void {
        if (!self.started) return;
        const snap = self.engine.snapshot();
        self.noteBuffering(snap.buffering);
        self.buffering = snap.buffering;
        self.playing = snap.playing;
        var index_changed = false;
        if (snap.audible) |a| {
            if (self.tags.get(a.tag)) |ti| {
                var item = ti.item;
                var pos = a.frame;
                self.playing_clip = ti.kind == .clip;
                self.audible = ti;
                self.audible_frame = a.frame;
                if (ti.kind == .clip) {
                    const seg = planner.Segment{ .track_index = 0, .start = 0, .end = null, .clip = ti.tr, .to_index = 1 };
                    const tp = planner.trackPositionOf(seg, a.frame, null);
                    if (tp.track_index == 1) item = ti.to.?;
                    pos = tp.position;
                }
                self.noteAudible(a.tag, ti, item);
                if (self.indexOf(item)) |idx| {
                    if (idx != self.index) {
                        self.skips = 0;
                        self.index = idx;
                        index_changed = true;
                        try self.events.append(self.gpa, .{ .song_changed = idx });
                    }
                }
                self.position = pos;
            }
        }
        for (self.queue.items, 0..) |it, i| {
            if (it.source) |s| {
                if (s.hasFailed() and !it.reported) {
                    it.reported = true;
                    self.skips += 1;
                    self.dirty = true;
                    if (self.log) |l| l.add("Skipping \"{s}\"", .{it.title});
                    try self.events.append(self.gpa, .{ .load_failed = i });
                }
            }
        }
        var changed = self.dirty or snap.last_taken != self.last_replanned;
        if (self.mixer) |m| {
            const v = m.changes();
            if (v != self.seen_version) {
                self.seen_version = v;
                changed = true;
            }
        }
        if (index_changed or self.dirty) self.ensureTransitions();
        if (changed) try self.replan();
        if (snap.ended and !self.finished) {
            self.finished = true;
            try self.events.append(self.gpa, .finished);
        }
    }

    pub fn state(self: *Player) State {
        var dur: ?u64 = null;
        if (self.index < self.queue.items.len) {
            if (self.queue.items[self.index].source) |s| dur = s.totalFrames();
        }
        return .{
            .index = self.index,
            .count = self.queue.items.len,
            .position = self.position,
            .duration = dur,
            .playing = self.playing,
            .buffering = self.buffering,
            .shuffle = self.shuffle,
            .repeat = self.repeat,
            .finished = self.finished,
        };
    }

    pub fn current(self: *Player) ?*Item {
        return if (self.index < self.queue.items.len) self.queue.items[self.index] else null;
    }

    pub fn nextItem(self: *Player) ?*Item {
        const n = self.after(self.index) orelse return null;
        return self.queue.items[n];
    }

    pub fn togglePause(self: *Player) void {
        self.playing = !self.playing;
        self.engine.setPlaying(self.playing);
    }

    pub fn next(self: *Player) !void {
        const count = self.queue.items.len;
        if (count == 0) return;
        const n = self.index + 1;
        if (n >= count and self.repeat != .all) return;
        try self.startAt(n % count, 0, true);
    }

    pub fn previous(self: *Player) !void {
        const count = self.queue.items.len;
        if (count == 0) return;
        const first = self.index == 0 and self.repeat != .all;
        if (self.position > restart_threshold or first) {
            try self.startAt(self.index, 0, true);
        } else {
            try self.startAt((self.index + count - 1) % count, 0, true);
        }
    }

    pub fn seekBy(self: *Player, forward: bool) !void {
        if (self.queue.items.len == 0) return;
        const play = self.playing;
        if (forward) {
            const target = self.position + seek_step;
            if (self.state().duration) |d| {
                if (target >= d) {
                    const count = self.queue.items.len;
                    if (self.index + 1 >= count and self.repeat != .all) return;
                    return self.startAt((self.index + 1) % count, 0, play);
                }
            }
            try self.startAt(self.index, target, play);
        } else {
            try self.startAt(self.index, self.position -| seek_step, play);
        }
    }

    pub fn setShuffle(self: *Player, on: bool) void {
        if (self.shuffle == on) return;
        self.shuffle = on;
        const cur = self.current() orelse return;
        if (on) {
            self.reshuffle(cur);
            self.index = 0;
        } else {
            self.queue.clearRetainingCapacity();
            self.queue.appendSliceAssumeCapacity(self.original.items);
            self.index = self.indexOf(cur) orelse 0;
        }
        self.dirty = true;
    }

    pub fn cycleRepeat(self: *Player) void {
        self.repeat = self.repeat.next();
        self.dirty = true;
    }

    pub fn takeEvents(self: *Player, out: *std.ArrayList(Event)) !void {
        try out.appendSlice(self.gpa, self.events.items);
        self.events.clearRetainingCapacity();
    }

    pub fn stop(self: *Player) void {
        self.engine.stop();
    }
};

test {
    _ = planner;
}

const testing = std.testing;

fn testEnv(gpa: Allocator, io: Io, nb: *[64]u8) !struct { store: *Store, engine: *Engine, dir: []const u8 } {
    var rnd: [6]u8 = undefined;
    io.random(&rnd);
    const dir = try std.fmt.bufPrint(nb, "/tmp/pq-player-{x}", .{rnd});
    const store = try Store.init(gpa, io, dir, 1 << 30);
    errdefer store.deinit();
    const engine = try Engine.init(gpa, io);
    return .{ .store = store, .engine = engine, .dir = dir };
}

fn pump(p: *Player, frames: usize) !void {
    var buf: [1024]i16 = undefined;
    var left = frames;
    while (left > 0) {
        const n: usize = @min(left, 512);
        _ = p.engine.fill();
        p.engine.pull(buf[0 .. n * 2]);
        try p.tick();
        left -= n;
    }
}

fn testItems(gpa: Allocator, paths: []const []const u8) ![]*Item {
    const out = try gpa.alloc(*Item, paths.len);
    for (paths, 0..) |p, i| out[i] = try Player.makeItem(gpa, p);
    return out;
}

test "plays the queue in order and finishes" {
    const gpa = testing.allocator;
    const io = testing.io;
    var nb: [64]u8 = undefined;
    const env = try testEnv(gpa, io, &nb);
    defer Io.Dir.cwd().deleteTree(io, env.dir) catch {};
    defer env.store.deinit();
    defer env.engine.deinit();
    var p = Player.init(gpa, io, env.store, env.engine);
    defer p.deinit();
    const its = try testItems(gpa, &.{ "test/fixtures/tone_44100.wav", "test/fixtures/tone.flac" });
    defer gpa.free(its);
    try p.setQueue(its, 0, true);
    var i: usize = 0;
    while (!p.state().finished and i < 4000) : (i += 1) {
        try pump(&p, 2048);
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expect(p.state().finished);
    var evs: std.ArrayList(Event) = .empty;
    defer evs.deinit(gpa);
    try p.takeEvents(&evs);
    var seen: [2]bool = .{ false, false };
    for (evs.items) |e| switch (e) {
        .song_changed => |k| seen[k] = true,
        else => {},
    };
    try testing.expect(seen[0] and seen[1]);
}

test "next, previous and repeat" {
    const gpa = testing.allocator;
    const io = testing.io;
    var nb: [64]u8 = undefined;
    const env = try testEnv(gpa, io, &nb);
    defer Io.Dir.cwd().deleteTree(io, env.dir) catch {};
    defer env.store.deinit();
    defer env.engine.deinit();
    var p = Player.init(gpa, io, env.store, env.engine);
    defer p.deinit();
    const its = try testItems(gpa, &.{ "test/fixtures/tone_44100.wav", "test/fixtures/tone.flac", "test/fixtures/tone_48000_mono.wav" });
    defer gpa.free(its);
    try p.setQueue(its, 0, true);
    try p.next();
    try testing.expectEqual(@as(usize, 1), p.state().index);
    try p.next();
    try p.next();
    try testing.expectEqual(@as(usize, 2), p.state().index);
    p.position = 10 * pcm.rate;
    try p.previous();
    try testing.expectEqual(@as(usize, 2), p.state().index);
    try testing.expectEqual(@as(u64, 0), p.state().position);
    try p.previous();
    try testing.expectEqual(@as(usize, 1), p.state().index);
    p.repeat = .all;
    try testing.expectEqual(@as(?usize, 0), p.after(2));
    p.repeat = .one;
    try testing.expectEqual(@as(?usize, 1), p.after(1));
    p.repeat = .off;
    try testing.expectEqual(@as(?usize, null), p.after(2));
}

test "shuffle keeps the current song first and unshuffle restores the order" {
    const gpa = testing.allocator;
    const io = testing.io;
    var nb: [64]u8 = undefined;
    const env = try testEnv(gpa, io, &nb);
    defer Io.Dir.cwd().deleteTree(io, env.dir) catch {};
    defer env.store.deinit();
    defer env.engine.deinit();
    var p = Player.init(gpa, io, env.store, env.engine);
    defer p.deinit();
    const its = try testItems(gpa, &.{ "test/fixtures/tone_44100.wav", "test/fixtures/tone.flac", "test/fixtures/tone_48000_mono.wav", "test/fixtures/tone.mp3" });
    defer gpa.free(its);
    try p.setQueue(its, 1, false);
    const cur = p.current().?;
    p.setShuffle(true);
    try testing.expect(p.queue.items[0] == cur);
    try testing.expectEqual(@as(usize, 0), p.state().index);
    try testing.expectEqual(@as(usize, 4), p.queue.items.len);
    p.setShuffle(false);
    try testing.expect(p.queue.items[1] == cur);
    try testing.expectEqual(@as(usize, 1), p.state().index);
}

test "songs added while playing keep their place and the current song" {
    const gpa = testing.allocator;
    const io = testing.io;
    var nb: [64]u8 = undefined;
    const env = try testEnv(gpa, io, &nb);
    defer Io.Dir.cwd().deleteTree(io, env.dir) catch {};
    defer env.store.deinit();
    defer env.engine.deinit();
    var p = Player.init(gpa, io, env.store, env.engine);
    defer p.deinit();
    const its = try testItems(gpa, &.{ "test/fixtures/tone.flac", "test/fixtures/tone_44100.wav", "test/fixtures/tone.mp3", "test/fixtures/tone_48000_mono.wav" });
    defer gpa.free(its);
    try p.setQueue(its[1..2], 0, true);
    try p.addItems(its[0..1], its[1]);
    try p.addItems(its[2..3], null);
    try testing.expectEqualSlices(*Item, its[0..3], p.queue.items);
    try testing.expectEqual(@as(usize, 1), p.state().index);
    p.setShuffle(true);
    try p.addItems(its[3..4], null);
    try testing.expect(p.current().? == its[1]);
    try testing.expectEqual(@as(usize, 4), p.queue.items.len);
    p.setShuffle(false);
    try testing.expectEqualSlices(*Item, its, p.queue.items);
}

test "a song that cannot be loaded is skipped and reported" {
    const gpa = testing.allocator;
    const io = testing.io;
    var nb: [64]u8 = undefined;
    const env = try testEnv(gpa, io, &nb);
    defer Io.Dir.cwd().deleteTree(io, env.dir) catch {};
    defer env.store.deinit();
    defer env.engine.deinit();
    var p = Player.init(gpa, io, env.store, env.engine);
    defer p.deinit();
    const its = try testItems(gpa, &.{ "test/fixtures/tone_44100.wav", "test/fixtures/not_audio.txt", "test/fixtures/tone.flac" });
    defer gpa.free(its);
    try p.setQueue(its, 0, true);
    var i: usize = 0;
    while (!p.state().finished and i < 4000) : (i += 1) {
        try pump(&p, 2048);
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expect(p.state().finished);
    var evs: std.ArrayList(Event) = .empty;
    defer evs.deinit(gpa);
    try p.takeEvents(&evs);
    var failed_idx: ?usize = null;
    var reached_last = false;
    for (evs.items) |e| switch (e) {
        .load_failed => |k| failed_idx = k,
        .song_changed => |k| if (k == 2) {
            reached_last = true;
        },
        else => {},
    };
    try testing.expectEqual(@as(?usize, 1), failed_idx);
    try testing.expect(reached_last);
}

const mix_transition = @import("mix_transition.zig");
const Excerpt = @import("excerpt.zig").Excerpt;

const MixFake = struct {
    gpa: Allocator,
    io: Io,
    store: *Store,
    gate: std.atomic.Value(bool) = .init(true),
    calls: std.atomic.Value(u32) = .init(0),

    fn backend(self: *MixFake) tm.Backend {
        return .{ .ctx = self, .bySongs = bySongs, .byExcerpts = byExcerpts, .source = source, .lastStatus = status, .lastError = errText };
    }

    fn bySongs(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8, _: []const u8) anyerror!*@import("mix_transition.zig").Mix {
        return error.Unused;
    }

    fn byExcerpts(ctx: ?*anyopaque, _: Excerpt, _: Excerpt, clip_path: []const u8, _: []const u8) anyerror!*@import("mix_transition.zig").Mix {
        const self: *MixFake = @ptrCast(@alignCast(ctx.?));
        while (!self.gate.load(.acquire)) try self.io.sleep(.fromMilliseconds(2), .awake);
        _ = self.calls.fetchAdd(1, .acq_rel);
        const samples = try self.gpa.alloc(i16, 4 * pcm.rate * 2);
        defer self.gpa.free(samples);
        @memset(samples, 1234);
        try pcm.writeWavFile(self.io, clip_path, samples);
        return mix_transition.fromSpectra(self.gpa, "{\"a_start_sec\":3,\"duration_sec\":4,\"c_resume_sec\":2,\"strategy_name\":\"Test\"}", clip_path, null);
    }

    fn source(ctx: ?*anyopaque, song: tm.Song) anyerror!*PcmSource {
        const self: *MixFake = @ptrCast(@alignCast(ctx.?));
        const s = try self.store.acquire(song.id, song.path);
        while (!s.isDone()) try self.io.sleep(.fromMilliseconds(2), .awake);
        if (s.hasFailed()) return error.Failed;
        return s;
    }

    fn status(_: ?*anyopaque) u16 {
        return 0;
    }

    fn errText(_: ?*anyopaque) []const u8 {
        return "";
    }
};

fn constWav(gpa: Allocator, io: Io, path: []const u8, seconds: u32, value: i16) !void {
    const samples = try gpa.alloc(i16, seconds * pcm.rate * 2);
    defer gpa.free(samples);
    @memset(samples, value);
    try pcm.writeWavFile(io, path, samples);
}

const Counts = struct { a: usize = 0, clip: usize = 0, b: usize = 0, other: usize = 0, total: usize = 0 };

fn pumpCount(p: *Player, frames: usize, c: *Counts) !void {
    var buf: [1024]i16 = undefined;
    var left = frames;
    while (left > 0) {
        const n: usize = @min(left, 512);
        _ = p.engine.fill();
        p.engine.pull(buf[0 .. n * 2]);
        try p.tick();
        for (0..n) |i| {
            switch (buf[i * 2]) {
                100 => c.a += 1,
                1234 => c.clip += 1,
                -200 => c.b += 1,
                0 => {},
                else => c.other += 1,
            }
        }
        c.total += n;
        left -= n;
        try p.io.sleep(.fromMicroseconds(300), .awake);
    }
}

fn runMixCase(release_after_frames: ?usize, expect: Counts) !void {
    const gpa = testing.allocator;
    const io = testing.io;
    var nb: [64]u8 = undefined;
    const env = try testEnv(gpa, io, &nb);
    defer Io.Dir.cwd().deleteTree(io, env.dir) catch {};
    defer env.store.deinit();
    defer env.engine.deinit();
    try Io.Dir.cwd().createDirPath(io, env.dir);
    const pa = try std.fmt.allocPrint(gpa, "{s}/a.wav", .{env.dir});
    defer gpa.free(pa);
    const pb = try std.fmt.allocPrint(gpa, "{s}/b.wav", .{env.dir});
    defer gpa.free(pb);
    try constWav(gpa, io, pa, 8, 100);
    try constWav(gpa, io, pb, 8, -200);
    var fake = MixFake{ .gpa = gpa, .io = io, .store = env.store };
    const mdir = try std.fmt.allocPrint(gpa, "{s}/mixes", .{env.dir});
    defer gpa.free(mdir);
    const mgr = try tm.Manager.init(gpa, io, fake.backend(), mdir, null, null, false);
    defer mgr.deinit();
    var chance = MixChance.init(gpa, 1);
    defer chance.deinit();
    chance.value = 1.0;
    var p = Player.init(gpa, io, env.store, env.engine);
    defer p.deinit();
    p.mixer = mgr;
    p.chance = &chance;
    p.mix_on = true;
    const its = try testItems(gpa, &.{ pa, pb });
    defer gpa.free(its);
    var c = Counts{};
    if (release_after_frames) |_| {
        fake.gate.store(false, .release);
        try p.setQueue(its, 0, true);
        try pumpCount(&p, release_after_frames.?, &c);
        fake.gate.store(true, .release);
    } else {
        try p.setQueue(its, 0, false);
        var i: usize = 0;
        while (mgr.status(its[0].id, its[1].id) != .ready) : (i += 1) {
            if (i > 3000) return error.Timeout;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        try p.startAt(0, 0, true);
    }
    {
        var i: usize = 0;
        while (mgr.status(its[0].id, its[1].id) != .ready and mgr.status(its[0].id, its[1].id) != .failed) : (i += 1) {
            if (i > 3000) return error.Timeout;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
    }
    var guard: usize = 0;
    while (!p.state().finished and guard < 100) : (guard += 1) try pumpCount(&p, 44100, &c);
    try testing.expect(p.state().finished);
    try testing.expectEqual(expect.a, c.a);
    try testing.expectEqual(expect.clip, c.clip);
    try testing.expectEqual(expect.b, c.b);
    try testing.expectEqual(@as(usize, 0), c.other);
}

test "a ready mix is played between the songs, sample exact" {
    try runMixCase(null, .{ .a = 3 * pcm.rate, .clip = 4 * pcm.rate, .b = 6 * pcm.rate });
}

test "a mix that arrives while the song plays is still used" {
    try runMixCase(pcm.rate, .{ .a = 3 * pcm.rate, .clip = 4 * pcm.rate, .b = 6 * pcm.rate });
}

test "a mix that arrives too late is not used" {
    try runMixCase(6 * pcm.rate, .{ .a = 8 * pcm.rate, .clip = 0, .b = 8 * pcm.rate });
}

test "buffering is written to the log with its cause and length" {
    const gpa = testing.allocator;
    const io = testing.io;
    var nb: [64]u8 = undefined;
    const env = try testEnv(gpa, io, &nb);
    defer Io.Dir.cwd().deleteTree(io, env.dir) catch {};
    defer env.store.deinit();
    defer env.engine.deinit();
    var log = try MixLog.init(gpa, io, null);
    defer log.deinit();
    var p = Player.init(gpa, io, env.store, env.engine);
    defer p.deinit();
    p.log = &log;
    p.noteBuffering(true);
    p.noteBuffering(true);
    p.noteBuffering(false);
    p.noteBuffering(false);
    try testing.expectEqual(@as(usize, 2), log.lines.items.len);
    try testing.expect(std.mem.indexOf(u8, log.lines.items[0], "Buffering at") != null);
    try testing.expect(std.mem.indexOf(u8, log.lines.items[1], "Buffering over after 0.") != null);
}
