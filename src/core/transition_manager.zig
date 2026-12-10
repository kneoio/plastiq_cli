const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const pcm = @import("pcm.zig");
const models = @import("models.zig");
const mix_transition = @import("mix_transition.zig");
const Mix = mix_transition.Mix;
const MixTransition = mix_transition.MixTransition;
const MixLog = @import("mix_log.zig").MixLog;
const excerpt = @import("excerpt.zig");
const Excerpt = excerpt.Excerpt;
const PcmSource = @import("pcm_store.zig").PcmSource;
const stitch_mod = @import("stitch.zig");
const clip_mod = @import("clip.zig");

pub const retry_failed_after_ms: i64 = 30_000;

pub const Status = enum { pending, ready, failed };

pub const Song = struct {
    id: []const u8,
    title: []const u8,
    path: []const u8,
    slug: ?[]const u8 = null,
};

pub const Backend = struct {
    ctx: ?*anyopaque,
    bySongs: *const fn (ctx: ?*anyopaque, slug_a: []const u8, slug_c: []const u8, clip_path: []const u8, analyze: []const u8) anyerror!*Mix,
    byExcerpts: *const fn (ctx: ?*anyopaque, a: Excerpt, c: Excerpt, clip_path: []const u8, analyze: []const u8) anyerror!*Mix,
    source: *const fn (ctx: ?*anyopaque, song: Song) anyerror!*PcmSource,
    lastStatus: *const fn (ctx: ?*anyopaque) u16,
    lastError: *const fn (ctx: ?*anyopaque) []const u8,
};

const OwnedSong = struct {
    id: []u8,
    title: []u8,
    path: []u8,
    slug: ?[]u8,

    fn make(gpa: Allocator, s: Song) !OwnedSong {
        const id = try gpa.dupe(u8, s.id);
        errdefer gpa.free(id);
        const title = try gpa.dupe(u8, s.title);
        errdefer gpa.free(title);
        const path = try gpa.dupe(u8, s.path);
        errdefer gpa.free(path);
        const slug = if (s.slug) |v| try gpa.dupe(u8, v) else null;
        return .{ .id = id, .title = title, .path = path, .slug = slug };
    }

    fn free(self: OwnedSong, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.title);
        gpa.free(self.path);
        if (self.slug) |v| gpa.free(v);
    }

    fn view(self: OwnedSong) Song {
        return .{ .id = self.id, .title = self.title, .path = self.path, .slug = self.slug };
    }
};

const Job = struct {
    a: OwnedSong,
    c: OwnedSong,
    key: []u8,

    fn free(self: Job, gpa: Allocator) void {
        self.a.free(gpa);
        self.c.free(gpa);
        gpa.free(self.key);
    }
};

const Entry = struct {
    status: Status,
    failed_at_ms: i64 = 0,
    mix: ?*Mix = null,
};

pub const Manager = struct {
    gpa: Allocator,
    io: Io,
    backend: Backend,
    dir: []u8,
    infos_path: ?[]u8,
    log: ?*MixLog,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    entries: std.StringHashMapUnmanaged(Entry) = .empty,
    queue: std.ArrayList(Job) = .empty,
    infos: std.StringHashMapUnmanaged(models.SongInfo) = .empty,
    infos_arena: std.heap.ArenaAllocator,
    current: ?[]u8 = null,
    cancel_current: bool = false,
    thread: ?std.Thread = null,
    quit: bool = false,
    version: std.atomic.Value(u64) = .init(1),
    stitching: bool,

    pub fn init(gpa: Allocator, io: Io, backend: Backend, mixes_dir: []const u8, infos_path: ?[]const u8, log: ?*MixLog, stitching: bool) !*Manager {
        const self = try gpa.create(Manager);
        errdefer gpa.destroy(self);
        const dir = try gpa.dupe(u8, mixes_dir);
        errdefer gpa.free(dir);
        const ip = if (infos_path) |p| try gpa.dupe(u8, p) else null;
        errdefer if (ip) |p| gpa.free(p);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .backend = backend,
            .dir = dir,
            .infos_path = ip,
            .log = log,
            .infos_arena = std.heap.ArenaAllocator.init(gpa),
            .stitching = stitching,
        };
        self.loadInfos();
        self.thread = try std.Thread.spawn(.{}, worker, .{self});
        return self;
    }

    pub fn shutdown(self: *Manager) void {
        self.mutex.lockUncancelable(self.io);
        self.quit = true;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        if (self.thread) |t| {
            if (self.busy()) t.detach() else t.join();
        }
        self.thread = null;
    }

    fn busy(self: *Manager) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.current != null;
    }

    pub fn deinit(self: *Manager) void {
        const was_busy = self.busy();
        self.shutdown();
        if (was_busy) return;
        var it = self.entries.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.mix) |m| m.deinit();
            self.gpa.free(e.key_ptr.*);
        }
        self.entries.deinit(self.gpa);
        for (self.queue.items) |j| j.free(self.gpa);
        self.queue.deinit(self.gpa);
        var ii = self.infos.keyIterator();
        while (ii.next()) |k| self.gpa.free(k.*);
        self.infos.deinit(self.gpa);
        self.infos_arena.deinit();
        if (self.current) |c| self.gpa.free(c);
        self.gpa.free(self.dir);
        if (self.infos_path) |p| self.gpa.free(p);
        self.gpa.destroy(self);
    }

    fn bump(self: *Manager) void {
        _ = self.version.fetchAdd(1, .acq_rel);
    }

    pub fn changes(self: *Manager) u64 {
        return self.version.load(.acquire);
    }

    pub fn status(self: *Manager, a_id: []const u8, c_id: []const u8) ?Status {
        var kb: [512]u8 = undefined;
        const key = std.fmt.bufPrint(&kb, "{s}__{s}", .{ a_id, c_id }) catch return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return if (self.entries.get(key)) |e| e.status else null;
    }

    pub fn lookup(self: *Manager, a_id: []const u8, c_id: []const u8) ?*const MixTransition {
        var kb: [512]u8 = undefined;
        const key = std.fmt.bufPrint(&kb, "{s}__{s}", .{ a_id, c_id }) catch return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const e = self.entries.get(key) orelse return null;
        if (e.status != .ready) return null;
        return if (e.mix) |m| &m.t else null;
    }

    pub fn infoOf(self: *Manager, id: []const u8) ?models.SongInfo {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.infos.get(id);
    }

    pub fn pendingCount(self: *Manager) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.queue.items.len + @as(usize, if (self.current != null) 1 else 0);
    }

    pub fn remember(self: *Manager, id: []const u8, info: models.SongInfo) void {
        self.mutex.lockUncancelable(self.io);
        const added = self.learnLocked(id, info);
        self.mutex.unlock(self.io);
        if (added) {
            self.saveInfos();
            self.bump();
        }
    }

    fn learnLocked(self: *Manager, id: []const u8, info: models.SongInfo) bool {
        if (self.infos.contains(id)) return false;
        const a = self.infos_arena.allocator();
        const key = self.gpa.dupe(u8, id) catch return false;
        const copy = mix_transition.dupeInfoInto(a, info) catch {
            self.gpa.free(key);
            return false;
        };
        self.infos.put(self.gpa, key, copy) catch {
            self.gpa.free(key);
            return false;
        };
        return true;
    }

    fn loadInfos(self: *Manager) void {
        const p = self.infos_path orelse return;
        const data = Io.Dir.cwd().readFileAlloc(self.io, p, self.gpa, .limited(16 << 20)) catch return;
        defer self.gpa.free(data);
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const root = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), data, .{}) catch return;
        if (root != .object) return;
        var it = root.object.iterator();
        while (it.next()) |e| {
            if (models.songInfoParse(scratch.allocator(), e.value_ptr.*)) |info| _ = self.learnLocked(e.key_ptr.*, info);
        }
    }

    fn saveInfos(self: *Manager) void {
        const p = self.infos_path orelse return;
        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        self.mutex.lockUncancelable(self.io);
        aw.writer.writeByte('{') catch {};
        var it = self.infos.iterator();
        var first = true;
        while (it.next()) |e| {
            if (!first) aw.writer.writeByte(',') catch {};
            first = false;
            aw.writer.print("{f}:{f}", .{ std.json.fmt(e.key_ptr.*, .{}), std.json.fmt(e.value_ptr.*, .{}) }) catch {};
        }
        aw.writer.writeByte('}') catch {};
        self.mutex.unlock(self.io);
        if (std.fs.path.dirname(p)) |d| Io.Dir.cwd().createDirPath(self.io, d) catch return;
        Io.Dir.cwd().writeFile(self.io, .{ .sub_path = p, .data = aw.written() }) catch {};
    }

    fn pairText(buf: []u8, a: []const u8, c: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "\"{s}\" -> \"{s}\"", .{ a, c }) catch "";
    }

    pub fn request(self: *Manager, a: Song, c: Song) void {
        var kb: [512]u8 = undefined;
        const key_s = std.fmt.bufPrint(&kb, "{s}__{s}", .{ a.id, c.id }) catch return;
        self.mutex.lockUncancelable(self.io);
        if (self.entries.get(key_s)) |e| {
            if (e.status == .ready or e.status == .pending) {
                self.mutex.unlock(self.io);
                return;
            }
            if (e.status == .failed and self.nowMs() - e.failed_at_ms < retry_failed_after_ms) {
                self.mutex.unlock(self.io);
                return;
            }
        }
        const job = self.makeJob(a, c, key_s) catch {
            self.mutex.unlock(self.io);
            return;
        };
        self.setEntryLocked(key_s, .{ .status = .pending }) catch {
            job.free(self.gpa);
            self.mutex.unlock(self.io);
            return;
        };
        self.queue.append(self.gpa, job) catch {
            job.free(self.gpa);
            self.mutex.unlock(self.io);
            return;
        };
        self.cond.signal(self.io);
        self.mutex.unlock(self.io);
        if (self.log) |l| {
            var pb: [600]u8 = undefined;
            l.add("Queued: {s}", .{pairText(&pb, a.title, c.title)});
        }
        self.bump();
    }

    pub fn retry(self: *Manager, a: Song, c: Song) void {
        var kb: [512]u8 = undefined;
        const key_s = std.fmt.bufPrint(&kb, "{s}__{s}", .{ a.id, c.id }) catch return;
        self.mutex.lockUncancelable(self.io);
        if (self.entries.getPtr(key_s)) |e| {
            if (e.status == .failed) e.failed_at_ms = -retry_failed_after_ms * 2;
        }
        self.mutex.unlock(self.io);
        self.request(a, c);
    }

    fn makeJob(self: *Manager, a: Song, c: Song, key: []const u8) !Job {
        const oa = try OwnedSong.make(self.gpa, a);
        errdefer oa.free(self.gpa);
        const oc = try OwnedSong.make(self.gpa, c);
        errdefer oc.free(self.gpa);
        const k = try self.gpa.dupe(u8, key);
        return .{ .a = oa, .c = oc, .key = k };
    }

    fn setEntryLocked(self: *Manager, key: []const u8, entry: Entry) !void {
        if (self.entries.getPtr(key)) |e| {
            if (e.mix) |m| {
                if (entry.mix != m) m.deinit();
            }
            e.* = entry;
            return;
        }
        const k = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(k);
        try self.entries.put(self.gpa, k, entry);
    }

    fn nowMs(self: *Manager) i64 {
        return Io.Clock.awake.now(self.io).toMilliseconds();
    }

    pub fn keepOnly(self: *Manager, pairs: []const [2][]const u8) void {
        var changed = false;
        self.mutex.lockUncancelable(self.io);
        var i: usize = 0;
        while (i < self.queue.items.len) {
            const j = self.queue.items[i];
            if (wanted(pairs, j.a.id, j.c.id)) {
                i += 1;
                continue;
            }
            _ = self.queue.orderedRemove(i);
            if (self.entries.fetchRemove(j.key)) |kv| self.gpa.free(kv.key);
            if (self.log) |l| {
                var pb: [600]u8 = undefined;
                l.add("Not needed any more: {s}", .{pairText(&pb, j.a.title, j.c.title)});
            }
            j.free(self.gpa);
            changed = true;
        }
        if (self.current) |cur| {
            var ok = false;
            for (pairs) |p| {
                var kb: [512]u8 = undefined;
                const k = std.fmt.bufPrint(&kb, "{s}__{s}", .{ p[0], p[1] }) catch continue;
                if (std.mem.eql(u8, k, cur)) ok = true;
            }
            if (!ok) self.cancel_current = true;
        }
        self.mutex.unlock(self.io);
        if (changed) self.bump();
    }

    fn wanted(pairs: []const [2][]const u8, a: []const u8, c: []const u8) bool {
        for (pairs) |p| if (std.mem.eql(u8, p[0], a) and std.mem.eql(u8, p[1], c)) return true;
        return false;
    }

    pub fn drop(self: *Manager, a_id: []const u8, c_id: []const u8) void {
        var kb: [512]u8 = undefined;
        const key = std.fmt.bufPrint(&kb, "{s}__{s}", .{ a_id, c_id }) catch return;
        self.mutex.lockUncancelable(self.io);
        if (self.entries.fetchRemove(key)) |kv| {
            if (kv.value.mix) |m| m.deinit();
            self.gpa.free(kv.key);
        }
        self.mutex.unlock(self.io);
        self.bump();
    }

    pub fn forget(self: *Manager, track_id: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(self.gpa);
        var it = self.entries.keyIterator();
        while (it.next()) |k| {
            var parts = std.mem.splitSequence(u8, k.*, "__");
            while (parts.next()) |p| {
                if (std.mem.eql(u8, p, track_id)) {
                    doomed.append(self.gpa, k.*) catch {};
                    break;
                }
            }
        }
        for (doomed.items) |k| {
            const owned = self.gpa.dupe(u8, k) catch continue;
            defer self.gpa.free(owned);
            if (self.entries.fetchRemove(owned)) |kv| {
                if (kv.value.mix) |m| m.deinit();
                self.gpa.free(kv.key);
            }
            self.deleteFilesLocked(owned);
        }
        var i: usize = 0;
        while (i < self.queue.items.len) {
            const j = self.queue.items[i];
            if (std.mem.eql(u8, j.a.id, track_id) or std.mem.eql(u8, j.c.id, track_id)) {
                _ = self.queue.orderedRemove(i);
                j.free(self.gpa);
            } else i += 1;
        }
        self.mutex.unlock(self.io);
        self.bump();
    }

    fn metaPath(self: *Manager, key: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.gpa, "{s}/{s}.json", .{ self.dir, key });
    }

    fn clipPath(self: *Manager, key: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.gpa, "{s}/{s}.clip", .{ self.dir, key });
    }

    fn deleteFilesLocked(self: *Manager, key: []const u8) void {
        const meta = self.metaPath(key) catch return;
        defer self.gpa.free(meta);
        const clip = self.clipPath(key) catch return;
        defer self.gpa.free(clip);
        const wav = std.fmt.allocPrint(self.gpa, "{s}.wav", .{clip}) catch return;
        defer self.gpa.free(wav);
        for ([_][]const u8{ meta, clip, wav }) |p| Io.Dir.cwd().deleteFile(self.io, p) catch {};
    }

    fn worker(self: *Manager) void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.queue.items.len == 0 and !self.quit) self.cond.waitUncancelable(self.io, &self.mutex);
            if (self.quit) {
                self.mutex.unlock(self.io);
                return;
            }
            const job = self.queue.orderedRemove(0);
            self.current = self.gpa.dupe(u8, job.key) catch null;
            self.cancel_current = false;
            self.mutex.unlock(self.io);
            self.process(job);
            job.free(self.gpa);
            self.mutex.lockUncancelable(self.io);
            if (self.current) |c| self.gpa.free(c);
            self.current = null;
            self.mutex.unlock(self.io);
            self.bump();
        }
    }

    fn isCancelled(self: *Manager) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.cancel_current or self.quit;
    }

    fn sec(buf: []u8, us: i64) []const u8 {
        return std.fmt.bufPrint(buf, "{d:.1}s", .{@as(f64, @floatFromInt(us)) / 1_000_000.0}) catch "";
    }

    fn process(self: *Manager, job: Job) void {
        var pb: [600]u8 = undefined;
        const pair = pairText(&pb, job.a.title, job.c.title);
        const result = self.make(job, pair);
        if (result) |mix| {
            self.mutex.lockUncancelable(self.io);
            self.setEntryLocked(job.key, .{ .status = .ready, .mix = mix }) catch {
                mix.deinit();
                self.mutex.unlock(self.io);
                return;
            };
            const learned_a = if (mix.t.info_a) |i| self.learnLocked(job.a.id, i) else false;
            const learned_c = if (mix.t.info_c) |i| self.learnLocked(job.c.id, i) else false;
            self.mutex.unlock(self.io);
            if (self.log) |l| {
                if (learned_a) self.logAbout(l, job.a.title, mix.t.info_a.?);
                if (learned_c) self.logAbout(l, job.c.title, mix.t.info_c.?);
            }
            if (learned_a or learned_c) self.saveInfos();
        } else |e| {
            const cancelled = self.isCancelled();
            self.mutex.lockUncancelable(self.io);
            if (cancelled) {
                if (self.entries.fetchRemove(job.key)) |kv| self.gpa.free(kv.key);
            } else {
                self.setEntryLocked(job.key, .{ .status = .failed, .failed_at_ms = self.nowMs() }) catch {};
            }
            self.mutex.unlock(self.io);
            if (self.log) |l| {
                if (cancelled) {
                    l.add("Cancelled: {s}", .{pair});
                } else {
                    l.add("FAILED: {s}: {s}", .{ pair, self.reason(e) });
                }
            }
        }
    }

    fn logAbout(_: *Manager, l: *MixLog, title: []const u8, info: models.SongInfo) void {
        l.add("About \"{s}\": {s}, {s} {s}, {d} bpm, {s}, {s}{s}{s}", .{
            title,
            info.camelot,
            info.key,
            info.scale,
            @as(i64, @intFromFloat(@round(info.bpm))),
            info.genre,
            info.style,
            if (info.mood != null) ", " else "",
            info.mood orelse "",
        });
    }

    fn reason(self: *Manager, e: anyerror) []const u8 {
        const st = self.backend.lastStatus(self.backend.ctx);
        if (e == error.HttpStatus) {
            const S = struct {
                var buf: [700]u8 = undefined;
            };
            return std.fmt.bufPrint(&S.buf, "HTTP {d} {s}", .{ st, self.backend.lastError(self.backend.ctx) }) catch "HTTP error";
        }
        return @errorName(e);
    }

    fn make(self: *Manager, job: Job, pair: []const u8) !*Mix {
        try Io.Dir.cwd().createDirPath(self.io, self.dir);
        if (try self.readCached(job.key)) |cached| {
            var sb: [128]u8 = undefined;
            if (self.log) |l| l.add("Saved mix reused: {s}{s}", .{ pair, mix_transition.strategyNote(&sb, cached.t.strategy) });
            return cached;
        }
        const clip = try self.clipPath(job.key);
        defer self.gpa.free(clip);
        const started = Io.Clock.awake.now(self.io);
        var analyze_buf: [2]u8 = undefined;
        var an: usize = 0;
        self.mutex.lockUncancelable(self.io);
        if (!self.infos.contains(job.a.id)) {
            analyze_buf[an] = 'a';
            an += 1;
        }
        if (!self.infos.contains(job.c.id)) {
            analyze_buf[an] = 'c';
            an += 1;
        }
        self.mutex.unlock(self.io);
        const analyze = analyze_buf[0..an];
        const mix = (try self.bySongs(job, pair, clip, analyze)) orelse try self.byExcerpts(job, pair, clip, analyze);
        var cur = mix;
        errdefer cur.deinit();
        const secs = @divTrunc(started.durationTo(Io.Clock.awake.now(self.io)).toMilliseconds(), 1000);
        if (self.log) |l| {
            var b1: [32]u8 = undefined;
            var b2: [32]u8 = undefined;
            var b3: [32]u8 = undefined;
            var sb: [128]u8 = undefined;
            l.add("Mix received in {d}s: {s}, starts at {s}, lasts {s}, next song continues at {s}{s}", .{
                secs,
                pair,
                sec(&b1, cur.t.a_start_us),
                sec(&b2, cur.t.duration_us),
                sec(&b3, cur.t.c_resume_us),
                mix_transition.strategyNote(&sb, cur.t.strategy),
            });
            if (mix_transition.decisionNote(self.gpa, cur.t.decided_by, cur.t.heard, cur.t.reasons, cur.t.without_ai) catch null) |d| {
                defer self.gpa.free(d);
                l.add("{s}", .{d});
            }
        }
        if (self.isCancelled()) return error.Cancelled;
        if (self.stitching) {
            const n = try self.stitch(job, cur, clip);
            cur.deinit();
            cur = n;
        }
        self.mutex.lockUncancelable(self.io);
        const ia = self.infos.get(job.a.id);
        const ic = self.infos.get(job.c.id);
        self.mutex.unlock(self.io);
        if (cur.t.info_a == null or cur.t.info_c == null) {
            const n = try mix_transition.derive(self.gpa, cur.t, cur.t.a_start_us, cur.t.duration_us, cur.t.c_resume_us, cur.t.clip_path, ia, ic);
            cur.deinit();
            cur = n;
        }
        try self.writeMeta(job.key, cur);
        return cur;
    }

    fn bySongs(self: *Manager, job: Job, pair: []const u8, clip: []const u8, analyze: []const u8) !?*Mix {
        const sa = job.a.slug orelse return null;
        const sc = job.c.slug orelse return null;
        if (self.log) |l| l.add("Sending by reference: {s}", .{pair});
        if (self.isCancelled()) return error.Cancelled;
        return self.backend.bySongs(self.backend.ctx, sa, sc, clip, analyze) catch |e| {
            const st = self.backend.lastStatus(self.backend.ctx);
            if (e != error.HttpStatus or (st != 400 and st != 404) or self.isCancelled()) return e;
            if (self.log) |l| l.add("Server took no song references (HTTP {d}), sending excerpts: {s}", .{ st, pair });
            return null;
        };
    }

    fn byExcerpts(self: *Manager, job: Job, pair: []const u8, clip: []const u8, analyze: []const u8) !*Mix {
        const dir = try std.fmt.allocPrint(self.gpa, "{s}/excerpts", .{self.dir});
        defer self.gpa.free(dir);
        const src_a = try self.backend.source(self.backend.ctx, job.a.view());
        const src_c = try self.backend.source(self.backend.ctx, job.c.view());
        var ea = try excerpt.cut(self.gpa, self.io, src_a, dir, job.a.id, .tail);
        defer ea.dispose(self.gpa, self.io);
        var ec = try excerpt.cut(self.gpa, self.io, src_c, dir, job.c.id, .head);
        defer ec.dispose(self.gpa, self.io);
        if (self.log) |l| l.add("Sending: {s} (end {d} KB, start {d} KB)", .{ pair, fileKb(self.io, ea.path), fileKb(self.io, ec.path) });
        if (self.isCancelled()) return error.Cancelled;
        return self.backend.byExcerpts(self.backend.ctx, ea, ec, clip, analyze);
    }

    fn fileKb(io: Io, path: []const u8) u64 {
        const st = Io.Dir.cwd().statFile(io, path, .{}) catch return 0;
        return st.size / 1024;
    }

    fn stitch(self: *Manager, job: Job, t: *Mix, clip: []const u8) !*Mix {
        const raw = try std.fmt.allocPrint(self.gpa, "{s}.pcm", .{clip});
        defer self.gpa.free(raw);
        const out = try std.fmt.allocPrint(self.gpa, "{s}.wav", .{clip});
        defer self.gpa.free(out);
        defer for ([_][]const u8{ raw, t.t.clip_path }) |p| Io.Dir.cwd().deleteFile(self.io, p) catch {};
        const src_a = try self.backend.source(self.backend.ctx, job.a.view());
        const src_c = try self.backend.source(self.backend.ctx, job.c.view());
        _ = try clip_mod.decodeToRaw(self.gpa, self.io, t.t.clip_path, raw);
        const r = try stitch_mod.stitch(self.gpa, self.io, .{
            .pcm_a = src_a.final_path,
            .pcm_c = src_c.final_path,
            .clip_pcm = raw,
            .a_start = @intCast(t.t.aStartFrames()),
            .c_resume = @intCast(t.t.cResumeFrames()),
            .out = out,
        });
        if (self.log) |l| l.add("Stitched: shift {d}/{d} samples, match {d}%/{d}%", .{
            r.lag_a,
            r.lag_c,
            @as(i64, @intFromFloat(@round(r.match_a * 100))),
            @as(i64, @intFromFloat(@round(r.match_c * 100))),
        });
        return mix_transition.derive(
            self.gpa,
            t.t,
            pcm.durationOf(@intCast(r.a_start)),
            pcm.durationOf(r.length),
            pcm.durationOf(@intCast(r.c_resume)),
            out,
            null,
            null,
        );
    }

    fn writeMeta(self: *Manager, key: []const u8, m: *Mix) !void {
        const p = try self.metaPath(key);
        defer self.gpa.free(p);
        var aw: Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        try mix_transition.toJson(m.t, &aw.writer);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = p, .data = aw.written() });
    }

    fn readCached(self: *Manager, key: []const u8) !?*Mix {
        const p = try self.metaPath(key);
        defer self.gpa.free(p);
        const data = Io.Dir.cwd().readFileAlloc(self.io, p, self.gpa, .limited(1 << 20)) catch return null;
        defer self.gpa.free(data);
        const m = mix_transition.fromJson(self.gpa, data) catch return null;
        _ = Io.Dir.cwd().statFile(self.io, m.t.clip_path, .{}) catch {
            m.deinit();
            return null;
        };
        return m;
    }
};

const tu = @import("test_util.zig");

const header_json = "{\"a_start_sec\":30,\"duration_sec\":8,\"c_resume_sec\":6,\"strategy_name\":\"Fade\"}";
const analysis_json = "{\"a\":{\"bpm\":90,\"key\":\"C\",\"scale\":\"major\",\"camelot\":\"8B\",\"genre\":\"Pop\",\"style\":\"Pop\"}}";

const Fake = struct {
    gpa: Allocator,
    io: Io,
    by_songs_calls: usize = 0,
    excerpt_calls: usize = 0,
    last_analyze: [4]u8 = undefined,
    last_analyze_len: usize = 0,
    a_offset: u64 = 99,
    c_offset: u64 = 99,
    songs_status: u16 = 0,
    fail_all: bool = false,
    src_a: ?*PcmSource = null,
    src_c: ?*PcmSource = null,
    delay_ms: i64 = 0,

    fn backend(self: *Fake) Backend {
        return .{ .ctx = self, .bySongs = bySongsFn, .byExcerpts = byExcerptsFn, .source = sourceFn, .lastStatus = statusFn, .lastError = errFn };
    }

    fn mk(self: *Fake, clip_path: []const u8, analyze: []const u8) !*Mix {
        if (self.delay_ms > 0) self.io.sleep(.fromMilliseconds(self.delay_ms), .awake) catch {};
        @memcpy(self.last_analyze[0..analyze.len], analyze);
        self.last_analyze_len = analyze.len;
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = clip_path, .data = "clip" });
        return mix_transition.fromSpectra(self.gpa, header_json, clip_path, analysis_json);
    }

    fn bySongsFn(ctx: ?*anyopaque, _: []const u8, _: []const u8, clip_path: []const u8, analyze: []const u8) anyerror!*Mix {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        self.by_songs_calls += 1;
        if (self.songs_status != 0) return error.HttpStatus;
        return self.mk(clip_path, analyze);
    }

    fn byExcerptsFn(ctx: ?*anyopaque, a: Excerpt, c: Excerpt, clip_path: []const u8, analyze: []const u8) anyerror!*Mix {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        self.excerpt_calls += 1;
        self.a_offset = a.offset_s;
        self.c_offset = c.offset_s;
        if (self.fail_all) return error.NoAnswer;
        return self.mk(clip_path, analyze);
    }

    fn sourceFn(ctx: ?*anyopaque, song: Song) anyerror!*PcmSource {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        return if (std.mem.eql(u8, song.id, "a")) self.src_a.? else self.src_c.?;
    }

    fn statusFn(ctx: ?*anyopaque) u16 {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        return self.songs_status;
    }

    fn errFn(_: ?*anyopaque) []const u8 {
        return "no";
    }
};

fn waitIdle(m: *Manager, io: Io) !void {
    var i: usize = 0;
    while (m.pendingCount() > 0) : (i += 1) {
        if (i > 2000) return error.Timeout;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
}

fn tmpDir(io: Io, buf: *[64]u8) ![]const u8 {
    var rnd: [6]u8 = undefined;
    io.random(&rnd);
    return std.fmt.bufPrint(buf, "/tmp/pq-tm-{x}", .{rnd});
}

const song_a = Song{ .id = "a", .title = "Song A", .path = "/x/a.mp3", .slug = "slug-a" };
const song_c = Song{ .id = "c", .title = "Song C", .path = "/x/c.mp3", .slug = "slug-c" };

test "two Mixpla songs go by reference, the answer is cached and reused" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var nb: [64]u8 = undefined;
    const root = try tmpDir(io, &nb);
    defer Io.Dir.cwd().deleteTree(io, root) catch {};
    const dir = try std.fmt.allocPrint(gpa, "{s}/mixes", .{root});
    defer gpa.free(dir);
    const infos = try std.fmt.allocPrint(gpa, "{s}/infos.json", .{root});
    defer gpa.free(infos);
    var log = try MixLog.init(gpa, io, null);
    defer log.deinit();
    var fake = Fake{ .gpa = gpa, .io = io };
    {
        const m = try Manager.init(gpa, io, fake.backend(), dir, infos, &log, false);
        defer m.deinit();
        m.request(song_a, song_c);
        try std.testing.expectEqual(Status.pending, m.status("a", "c").?);
        try waitIdle(m, io);
        try std.testing.expectEqual(Status.ready, m.status("a", "c").?);
        try std.testing.expectEqual(@as(usize, 1), fake.by_songs_calls);
        try std.testing.expectEqual(@as(usize, 0), fake.excerpt_calls);
        try std.testing.expectEqualStrings("ac", fake.last_analyze[0..fake.last_analyze_len]);
        const t = m.lookup("a", "c").?;
        try std.testing.expectEqual(@as(i64, 30_000_000), t.a_start_us);
        try std.testing.expectEqualStrings("Fade", t.strategy.?);
        try std.testing.expect(m.infoOf("a") != null);
        m.request(song_a, song_c);
        try std.testing.expectEqual(@as(usize, 1), fake.by_songs_calls);
    }
    {
        const m = try Manager.init(gpa, io, fake.backend(), dir, infos, &log, false);
        defer m.deinit();
        try std.testing.expect(m.infoOf("a") != null);
        m.request(song_a, song_c);
        try waitIdle(m, io);
        try std.testing.expectEqual(Status.ready, m.status("a", "c").?);
        try std.testing.expectEqual(@as(usize, 1), fake.by_songs_calls);
        try std.testing.expectEqual(@as(i64, 30_000_000), m.lookup("a", "c").?.a_start_us);
    }
    const lines = try log.tail(gpa, 50);
    defer {
        for (lines) |l| gpa.free(l);
        gpa.free(lines);
    }
    var saw_reused = false;
    var saw_ref = false;
    for (lines) |l| {
        if (std.mem.indexOf(u8, l, "Saved mix reused") != null) saw_reused = true;
        if (std.mem.indexOf(u8, l, "Sending by reference") != null) saw_ref = true;
    }
    try std.testing.expect(saw_reused and saw_ref);
}

test "excerpts are sent for local songs and when the server takes no references" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var nb: [64]u8 = undefined;
    const root = try tmpDir(io, &nb);
    defer Io.Dir.cwd().deleteTree(io, root) catch {};
    const dir = try std.fmt.allocPrint(gpa, "{s}/mixes", .{root});
    defer gpa.free(dir);
    var log = try MixLog.init(gpa, io, null);
    defer log.deinit();
    const sa = try tu.makeSource(gpa, io, "a", 100 * pcm.rate, 40);
    defer tu.freeSource(sa);
    const sc = try tu.makeSource(gpa, io, "c", 60 * pcm.rate, 50);
    defer tu.freeSource(sc);
    var fake = Fake{ .gpa = gpa, .io = io, .src_a = sa, .src_c = sc, .songs_status = 404 };
    const m = try Manager.init(gpa, io, fake.backend(), dir, null, &log, false);
    defer m.deinit();
    m.request(song_a, song_c);
    try waitIdle(m, io);
    try std.testing.expectEqual(Status.ready, m.status("a", "c").?);
    try std.testing.expectEqual(@as(usize, 1), fake.by_songs_calls);
    try std.testing.expectEqual(@as(usize, 1), fake.excerpt_calls);
    try std.testing.expectEqual(@as(u64, 60), fake.a_offset);
    try std.testing.expectEqual(@as(u64, 0), fake.c_offset);
    const local_a = Song{ .id = "a", .title = "A", .path = "/x/a.mp3" };
    const local_c = Song{ .id = "c2", .title = "C2", .path = "/x/c2.mp3" };
    m.request(local_a, local_c);
    try waitIdle(m, io);
    try std.testing.expectEqual(@as(usize, 1), fake.by_songs_calls);
    try std.testing.expectEqual(@as(usize, 2), fake.excerpt_calls);
}

test "a failed pair is not retried at once, and a queued pair can be dropped" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var nb: [64]u8 = undefined;
    const root = try tmpDir(io, &nb);
    defer Io.Dir.cwd().deleteTree(io, root) catch {};
    const dir = try std.fmt.allocPrint(gpa, "{s}/mixes", .{root});
    defer gpa.free(dir);
    var log = try MixLog.init(gpa, io, null);
    defer log.deinit();
    const sa = try tu.makeSource(gpa, io, "a", 100 * pcm.rate, 40);
    defer tu.freeSource(sa);
    const sc = try tu.makeSource(gpa, io, "c", 60 * pcm.rate, 50);
    defer tu.freeSource(sc);
    var fake = Fake{ .gpa = gpa, .io = io, .src_a = sa, .src_c = sc, .fail_all = true, .delay_ms = 0 };
    const m = try Manager.init(gpa, io, fake.backend(), dir, null, &log, false);
    defer m.deinit();
    const loc_a = Song{ .id = "a", .title = "A", .path = "/x/a.mp3" };
    const loc_c = Song{ .id = "c", .title = "C", .path = "/x/c.mp3" };
    m.request(loc_a, loc_c);
    try waitIdle(m, io);
    try std.testing.expectEqual(Status.failed, m.status("a", "c").?);
    try std.testing.expect(m.lookup("a", "c") == null);
    m.request(loc_a, loc_c);
    try std.testing.expectEqual(Status.failed, m.status("a", "c").?);
    try std.testing.expectEqual(@as(usize, 1), fake.excerpt_calls);
    m.retry(loc_a, loc_c);
    try waitIdle(m, io);
    try std.testing.expectEqual(@as(usize, 2), fake.excerpt_calls);
}

test "keepOnly drops queued pairs that are not wanted" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var nb: [64]u8 = undefined;
    const root = try tmpDir(io, &nb);
    defer Io.Dir.cwd().deleteTree(io, root) catch {};
    const dir = try std.fmt.allocPrint(gpa, "{s}/mixes", .{root});
    defer gpa.free(dir);
    var log = try MixLog.init(gpa, io, null);
    defer log.deinit();
    var fake = Fake{ .gpa = gpa, .io = io, .delay_ms = 150 };
    const m = try Manager.init(gpa, io, fake.backend(), dir, null, &log, false);
    defer m.deinit();
    m.request(song_a, song_c);
    const song_d = Song{ .id = "d", .title = "D", .path = "/x/d.mp3", .slug = "slug-d" };
    const song_e = Song{ .id = "e", .title = "E", .path = "/x/e.mp3", .slug = "slug-e" };
    m.request(song_c, song_d);
    m.request(song_d, song_e);
    m.keepOnly(&.{.{ "a", "c" }});
    try std.testing.expect(m.status("c", "d") == null);
    try std.testing.expect(m.status("d", "e") == null);
    try waitIdle(m, io);
    try std.testing.expectEqual(Status.ready, m.status("a", "c").?);
    try std.testing.expectEqual(@as(usize, 1), fake.by_songs_calls);
}
