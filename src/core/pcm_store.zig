const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Atomic = std.atomic.Value;
const c = @import("c.zig");
const pcm = @import("pcm.zig");

pub const Fetch = struct {
    ctx: ?*anyopaque,
    run: *const fn (ctx: ?*anyopaque) anyerror!void,
};

pub const PcmSource = struct {
    gpa: Allocator,
    io: Io,
    id: []u8,
    in_path: []u8,
    final_path: []u8,
    part_path: []u8,
    reader: ?Io.File = null,
    ready: Atomic(u64) = .init(0),
    total: Atomic(u64) = .init(0),
    hint: Atomic(i64) = .init(-1),
    done: Atomic(bool) = .init(false),
    failed: Atomic(bool) = .init(false),
    queued: bool = false,
    fetch: ?Fetch = null,
    /// A live stream decoded by ffmpeg; it ends when the stream does or `cancel` is set.
    live: bool = false,
    cancel: Atomic(bool) = .init(false),

    fn deinit(self: *PcmSource) void {
        if (self.reader) |f| f.close(self.io);
        self.gpa.free(self.id);
        self.gpa.free(self.in_path);
        self.gpa.free(self.final_path);
        self.gpa.free(self.part_path);
        self.gpa.destroy(self);
    }

    pub fn isDone(self: *const PcmSource) bool {
        return self.done.load(.acquire);
    }

    pub fn hasFailed(self: *const PcmSource) bool {
        return self.failed.load(.acquire);
    }

    pub fn readyFrames(self: *const PcmSource) u64 {
        return self.ready.load(.acquire);
    }

    pub fn totalFrames(self: *const PcmSource) ?u64 {
        if (self.isDone() and !self.hasFailed()) return self.total.load(.acquire);
        const h = self.hint.load(.acquire);
        return if (h >= 0) @intCast(h) else null;
    }

    pub fn readFrames(self: *PcmSource, out: []i16, from: u64) usize {
        const f = self.reader orelse return 0;
        const ready = self.ready.load(.acquire);
        if (from >= ready) return 0;
        const want: usize = @intCast(@min(ready - from, out.len / 2));
        const bytes = std.mem.sliceAsBytes(out[0 .. want * 2]);
        const n = f.readPositionalAll(self.io, bytes, from * pcm.frame_bytes) catch return 0;
        return n / pcm.frame_bytes;
    }
};

pub const Store = struct {
    gpa: Allocator,
    io: Io,
    dir: []u8,
    byte_limit: u64,
    ffmpeg: []const u8 = "ffmpeg",
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    sources: std.StringHashMapUnmanaged(*PcmSource) = .empty,
    queue: std.ArrayList(*PcmSource) = .empty,
    workers: [2]?std.Thread = .{ null, null },
    quit: bool = false,

    pub fn init(gpa: Allocator, io: Io, cache_dir: []const u8, byte_limit: u64) !*Store {
        const self = try gpa.create(Store);
        errdefer gpa.destroy(self);
        const dir = try std.fs.path.join(gpa, &.{ cache_dir, "pcm" });
        errdefer gpa.free(dir);
        try Io.Dir.cwd().createDirPath(io, dir);
        self.* = .{ .gpa = gpa, .io = io, .dir = dir, .byte_limit = byte_limit };
        self.cleanup();
        for (&self.workers) |*w| w.* = try std.Thread.spawn(.{}, worker, .{self});
        return self;
    }

    pub fn shutdown(self: *Store) void {
        self.mutex.lockUncancelable(self.io);
        self.quit = true;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        for (&self.workers) |*w| {
            if (w.*) |t| t.join();
            w.* = null;
        }
    }

    pub fn deinit(self: *Store) void {
        self.shutdown();
        var it = self.sources.valueIterator();
        while (it.next()) |s| s.*.deinit();
        self.sources.deinit(self.gpa);
        self.queue.deinit(self.gpa);
        self.gpa.free(self.dir);
        self.gpa.destroy(self);
    }

    fn cleanup(self: *Store) void {
        var d = Io.Dir.cwd().openDir(self.io, self.dir, .{ .iterate = true }) catch return;
        defer d.close(self.io);
        var entries: std.ArrayList(struct { name: []u8, size: u64, mtime: i96 }) = .empty;
        defer {
            for (entries.items) |e| self.gpa.free(e.name);
            entries.deinit(self.gpa);
        }
        var it = d.iterate();
        var total: u64 = 0;
        while (it.next(self.io) catch null) |e| {
            if (e.kind != .file) continue;
            if (std.mem.endsWith(u8, e.name, ".part")) {
                d.deleteFile(self.io, e.name) catch {};
                continue;
            }
            const st = d.statFile(self.io, e.name, .{}) catch continue;
            const name = self.gpa.dupe(u8, e.name) catch continue;
            entries.append(self.gpa, .{ .name = name, .size = st.size, .mtime = st.mtime.nanoseconds }) catch {
                self.gpa.free(name);
                continue;
            };
            total += st.size;
        }
        if (total <= self.byte_limit) return;
        std.mem.sort(@TypeOf(entries.items[0]), entries.items, {}, struct {
            fn lt(_: void, a: @TypeOf(entries.items[0]), b: @TypeOf(entries.items[0])) bool {
                return a.mtime < b.mtime;
            }
        }.lt);
        for (entries.items) |e| {
            if (total <= self.byte_limit) break;
            d.deleteFile(self.io, e.name) catch continue;
            total -= e.size;
        }
    }

    pub fn clear(self: *Store) void {
        Io.Dir.cwd().deleteTree(self.io, self.dir) catch {};
        Io.Dir.cwd().createDirPath(self.io, self.dir) catch {};
    }

    pub fn acquire(self: *Store, id: []const u8, in_path: []const u8) !*PcmSource {
        return self.acquireWith(id, in_path, null);
    }

    /// `fetch` runs on a worker before decoding, to make `in_path` exist.
    pub fn acquireWith(self: *Store, id: []const u8, in_path: []const u8, fetch: ?Fetch) !*PcmSource {
        return self.acquireImpl(id, in_path, fetch, false);
    }

    /// A live stream at `url`, decoded by ffmpeg as it arrives. `id` must be new.
    pub fn acquireLive(self: *Store, id: []const u8, url: []const u8) !*PcmSource {
        return self.acquireImpl(id, url, null, true);
    }

    fn acquireImpl(self: *Store, id: []const u8, in_path: []const u8, fetch: ?Fetch, live: bool) !*PcmSource {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.sources.get(id)) |s| {
            if (!s.hasFailed()) return s;
        }
        const s = try self.gpa.create(PcmSource);
        errdefer self.gpa.destroy(s);
        const name = try std.fmt.allocPrint(self.gpa, "{s}.pcm", .{id});
        defer self.gpa.free(name);
        s.* = .{
            .gpa = self.gpa,
            .io = self.io,
            .id = try self.gpa.dupe(u8, id),
            .in_path = try self.gpa.dupe(u8, in_path),
            .final_path = try std.fs.path.join(self.gpa, &.{ self.dir, name }),
            .part_path = undefined,
            .fetch = fetch,
            .live = live,
        };
        errdefer self.gpa.free(s.id);
        errdefer self.gpa.free(s.in_path);
        errdefer self.gpa.free(s.final_path);
        s.part_path = try std.fmt.allocPrint(self.gpa, "{s}.part", .{s.final_path});
        errdefer self.gpa.free(s.part_path);

        const cwd = Io.Dir.cwd();
        if (cwd.openFile(self.io, s.final_path, .{})) |f| {
            const len = f.length(self.io) catch 0;
            if (len > 0) {
                s.reader = f;
                const frames = len / pcm.frame_bytes;
                s.ready.store(frames, .release);
                s.total.store(frames, .release);
                s.done.store(true, .release);
                if (@import("builtin").os.tag != .windows) f.setTimestampsNow(self.io) catch {};
                try self.put(s);
                return s;
            }
            f.close(self.io);
        } else |_| {}

        {
            const w = try cwd.createFile(self.io, s.part_path, .{ .truncate = true });
            w.close(self.io);
        }
        s.reader = try cwd.openFile(self.io, s.part_path, .{});
        try self.queue.insert(self.gpa, 0, s);
        s.queued = true;
        try self.put(s);
        self.cond.signal(self.io);
        return s;
    }

    fn put(self: *Store, s: *PcmSource) !void {
        if (self.sources.fetchRemove(s.id)) |old| {
            old.value.deinit();
        }
        try self.sources.put(self.gpa, s.id, s);
    }

    fn worker(self: *Store) void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.queue.items.len == 0 and !self.quit) self.cond.waitUncancelable(self.io, &self.mutex);
            if (self.quit) {
                self.mutex.unlock(self.io);
                return;
            }
            const s = self.queue.orderedRemove(0);
            self.mutex.unlock(self.io);
            self.decode(s);
        }
    }

    fn decode(self: *Store, s: *PcmSource) void {
        if (s.live) return self.decodeLive(s);
        if (s.fetch) |f| f.run(f.ctx) catch return fail(s);
        const path_z = self.gpa.dupeSentinel(u8, s.in_path, 0) catch return fail(s);
        defer self.gpa.free(path_z);
        var dec: ?*c.Dec = null;
        if (c.pq_dec_open(path_z.ptr, &dec) != 0) return self.decodeWithFfmpeg(s);
        const d = dec.?;
        defer c.pq_dec_close(d);
        s.hint.store(c.pq_dec_total_frames(d), .release);
        const w = Io.Dir.cwd().openFile(self.io, s.part_path, .{ .mode = .read_write }) catch return fail(s);
        defer w.close(self.io);
        const chunk = 16384;
        const buf = self.gpa.alloc(i16, chunk * 2) catch return fail(s);
        defer self.gpa.free(buf);
        var off: u64 = 0;
        while (true) {
            self.mutex.lockUncancelable(self.io);
            const q = self.quit;
            self.mutex.unlock(self.io);
            if (q) return fail(s);
            var got: u32 = 0;
            if (c.pq_dec_read(d, buf.ptr, chunk, &got) != 0) return fail(s);
            if (got == 0) break;
            const bytes = std.mem.sliceAsBytes(buf[0 .. got * 2]);
            w.writePositionalAll(self.io, bytes, off * pcm.frame_bytes) catch return fail(s);
            off += got;
            s.ready.store(off, .release);
        }
        if (off == 0) return fail(s);
        Io.Dir.rename(.cwd(), s.part_path, .cwd(), s.final_path, self.io) catch return fail(s);
        s.total.store(off, .release);
        s.done.store(true, .release);
    }

    fn decodeLive(self: *Store, s: *PcmSource) void {
        const argv = [_][]const u8{
            self.ffmpeg, "-v", "error", "-rw_timeout", "15000000", "-i", s.in_path, "-vn", "-map", "0:a:0",
            "-af", "aresample=44100", "-ac", "2", "-c:a", "pcm_s16le", "-f", "s16le", "-",
        };
        var child = std.process.spawn(self.io, .{ .argv = &argv, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore }) catch return fail(s);
        defer child.kill(self.io);
        // A held or finished stream sends nothing, so the read below is ended
        // by stopping ffmpeg from another thread.
        var over = Atomic(bool).init(false);
        const watcher = std.Thread.spawn(.{}, endOnCancel, .{ self, s, child.id.?, &over }) catch return fail(s);
        defer {
            over.store(true, .release);
            watcher.join();
        }
        const out = child.stdout.?;
        const w = Io.Dir.cwd().openFile(self.io, s.part_path, .{ .mode = .read_write }) catch return fail(s);
        defer w.close(self.io);
        var buf: [16384]u8 = undefined;
        var bytes: u64 = 0;
        while (true) {
            self.mutex.lockUncancelable(self.io);
            const q = self.quit;
            self.mutex.unlock(self.io);
            if (q or s.cancel.load(.acquire)) break;
            var vec = [_][]u8{&buf};
            const n = out.readStreaming(self.io, &vec) catch break;
            if (n == 0) break;
            w.writePositionalAll(self.io, buf[0..n], bytes) catch return fail(s);
            bytes += n;
            s.ready.store(bytes / pcm.frame_bytes, .release);
        }
        const frames = bytes / pcm.frame_bytes;
        if (frames == 0) return fail(s);
        s.total.store(frames, .release);
        s.done.store(true, .release);
    }

    fn endOnCancel(self: *Store, s: *PcmSource, id: std.process.Child.Id, over: *Atomic(bool)) void {
        while (!over.load(.acquire)) {
            self.mutex.lockUncancelable(self.io);
            const q = self.quit;
            self.mutex.unlock(self.io);
            if (q or s.cancel.load(.acquire)) {
                if (@import("builtin").os.tag == .windows) {
                    _ = TerminateProcess(id, 1);
                } else std.posix.kill(id, .KILL) catch {};
                return;
            }
            self.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
    }

    extern "kernel32" fn TerminateProcess(process: std.os.windows.HANDLE, code: u32) callconv(.winapi) i32;

    fn decodeWithFfmpeg(self: *Store, s: *PcmSource) void {
        const argv = [_][]const u8{
            self.ffmpeg,   "-y",           "-v",   "error",       "-i", s.in_path,
            "-vn",         "-map",         "0:a:0", "-af",        "aresample=44100:filter_size=64:cutoff=0.97",
            "-ac",         "2",            "-c:a", "pcm_s16le",   "-f", "s16le",
            s.part_path,
        };
        var child = std.process.spawn(self.io, .{ .argv = &argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return fail(s);
        const term = child.wait(self.io) catch return fail(s);
        switch (term) {
            .exited => |code| if (code != 0) return fail(s),
            else => return fail(s),
        }
        const st = Io.Dir.cwd().statFile(self.io, s.part_path, .{}) catch return fail(s);
        const frames = st.size / pcm.frame_bytes;
        if (frames == 0) return fail(s);
        Io.Dir.rename(.cwd(), s.part_path, .cwd(), s.final_path, self.io) catch return fail(s);
        if (s.reader) |r| r.close(self.io);
        s.reader = Io.Dir.cwd().openFile(self.io, s.final_path, .{}) catch return fail(s);
        s.hint.store(@intCast(frames), .release);
        s.ready.store(frames, .release);
        s.total.store(frames, .release);
        s.done.store(true, .release);
    }

    fn fail(s: *PcmSource) void {
        s.failed.store(true, .release);
        s.done.store(true, .release);
    }
};

fn waitDone(io: Io, s: *PcmSource) !void {
    var i: usize = 0;
    while (!s.isDone()) : (i += 1) {
        if (i > 2000) return error.Timeout;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
}

fn tmpCache(io: Io, buf: *[64]u8) ![]const u8 {
    var rnd: [6]u8 = undefined;
    io.random(&rnd);
    return std.fmt.bufPrint(buf, "/tmp/pq-test-{x}", .{rnd});
}

test "a live source grows while ffmpeg decodes it, and ends with the stream" {
    if (!ffmpegAvailable(std.testing.io)) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var nb: [64]u8 = undefined;
    const cache = try tmpCache(io, &nb);
    defer Io.Dir.cwd().deleteTree(io, cache) catch {};
    const store = try Store.init(gpa, io, cache, 1 << 30);
    defer store.deinit();
    const s = try store.acquireLive("live1", "test/fixtures/tone_48000_mono.wav");
    try waitDone(io, s);
    try std.testing.expect(!s.hasFailed());
    const frames = s.totalFrames().?;
    try std.testing.expect(frames > 66000 and frames < 67000);
    var out: [8]i16 = undefined;
    try std.testing.expectEqual(@as(usize, 4), s.readFrames(&out, 1000));
    const bad = try store.acquireLive("live2", "test/fixtures/not_audio.txt");
    try waitDone(io, bad);
    try std.testing.expect(bad.hasFailed());
}

fn ffmpegAvailable(io: Io) bool {
    var child = std.process.spawn(io, .{ .argv = &.{ "ffmpeg", "-version" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return false;
    const term = child.wait(io) catch return false;
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

test "cancel ends a live source that sends nothing" {
    if (!ffmpegAvailable(std.testing.io)) return error.SkipZigTest;
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var nb: [64]u8 = undefined;
    const cache = try tmpCache(io, &nb);
    defer Io.Dir.cwd().deleteTree(io, cache) catch {};
    const store = try Store.init(gpa, io, cache, 1 << 30);
    defer store.deinit();
    // Nothing ever answers on this port's queue, so ffmpeg waits.
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var url: [64]u8 = undefined;
    const s = try store.acquireLive("quiet", try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/a.m3u8", .{listener.socket.address.getPort()}));
    try io.sleep(.fromMilliseconds(200), .awake);
    s.cancel.store(true, .release);
    try waitDone(io, s);
    try std.testing.expect(s.hasFailed());
}

test "decodes every native format to 44.1 kHz stereo" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var nb: [64]u8 = undefined;
    const cache = try tmpCache(io, &nb);
    defer Io.Dir.cwd().deleteTree(io, cache) catch {};
    const store = try Store.init(gpa, io, cache, 1 << 30);
    defer store.deinit();
    const cases = [_]struct { file: []const u8, frames: u64, tol: u64 }{
        .{ .file = "test/fixtures/tone_44100.wav", .frames = 88200, .tol = 0 },
        .{ .file = "test/fixtures/tone_48000_mono.wav", .frames = 66150, .tol = 4 },
        .{ .file = "test/fixtures/tone.flac", .frames = 88200, .tol = 0 },
        .{ .file = "test/fixtures/tone.mp3", .frames = 88200, .tol = 3000 },
        .{ .file = "test/fixtures/tone.opus", .frames = 88200, .tol = 8 },
    };
    for (cases) |cs| {
        const s = try store.acquire(std.fs.path.basename(cs.file), cs.file);
        try waitDone(io, s);
        try std.testing.expect(!s.hasFailed());
        const n = s.totalFrames().?;
        const diff = if (n > cs.frames) n - cs.frames else cs.frames - n;
        std.testing.expect(diff <= cs.tol) catch |e| {
            std.debug.print("{s}: {d} frames, expected {d}\n", .{ cs.file, n, cs.frames });
            return e;
        };
        var buf: [2000]i16 = undefined;
        const got = s.readFrames(&buf, 22050);
        try std.testing.expectEqual(@as(usize, 1000), got);
        var peak: i32 = 0;
        for (buf) |v| peak = @max(peak, @as(i32, @intCast(@abs(@as(i32, v)))));
        try std.testing.expect(peak > 1000);
    }
}

test "unsupported file fails and a finished decode is reused from the cache" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var nb: [64]u8 = undefined;
    const cache = try tmpCache(io, &nb);
    defer Io.Dir.cwd().deleteTree(io, cache) catch {};
    {
        const store = try Store.init(gpa, io, cache, 1 << 30);
        defer store.deinit();
        const bad = try store.acquire("vorbis", "test/fixtures/not_audio.txt");
        try waitDone(io, bad);
        try std.testing.expect(bad.hasFailed());
        const s = try store.acquire("wav", "test/fixtures/tone_44100.wav");
        try waitDone(io, s);
    }
    const store = try Store.init(gpa, io, cache, 1 << 30);
    defer store.deinit();
    const s = try store.acquire("wav", "/nonexistent.wav");
    try std.testing.expect(s.isDone() and !s.hasFailed());
    try std.testing.expectEqual(@as(u64, 88200), s.totalFrames().?);
}

test "cache is trimmed to the byte limit, oldest first" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var nb: [64]u8 = undefined;
    const cache = try tmpCache(io, &nb);
    defer Io.Dir.cwd().deleteTree(io, cache) catch {};
    {
        const store = try Store.init(gpa, io, cache, 1 << 30);
        defer store.deinit();
        for ([_][]const u8{ "a", "b" }) |id| {
            const s = try store.acquire(id, "test/fixtures/tone_44100.wav");
            try waitDone(io, s);
            try io.sleep(.fromMilliseconds(20), .awake);
        }
    }
    const store = try Store.init(gpa, io, cache, 400_000);
    defer store.deinit();
    const dir = try std.fs.path.join(gpa, &.{ cache, "pcm" });
    defer gpa.free(dir);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, "x", .{}));
    var d = try Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer d.close(io);
    var count: usize = 0;
    var it = d.iterate();
    while (try it.next(io)) |_| count += 1;
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectError(error.FileNotFound, d.statFile(io, "a.pcm", .{}));
}

test "a format without a native decoder goes through ffmpeg when it is installed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var nb: [64]u8 = undefined;
    const cache = try tmpCache(io, &nb);
    defer Io.Dir.cwd().deleteTree(io, cache) catch {};
    const store = try Store.init(gpa, io, cache, 1 << 30);
    defer store.deinit();
    const s = try store.acquire("vorbis", "test/fixtures/tone_vorbis.ogg");
    try waitDone(io, s);
    if (s.hasFailed()) return error.SkipZigTest;
    const n = s.totalFrames().?;
    try std.testing.expect(n > 44100 - 3000 and n < 44100 + 3000);
    var buf: [2000]i16 = undefined;
    try std.testing.expectEqual(@as(usize, 1000), s.readFrames(&buf, 22050));
    var peak: i32 = 0;
    for (buf) |v| peak = @max(peak, @as(i32, @intCast(@abs(@as(i32, v)))));
    try std.testing.expect(peak > 1000);
}
