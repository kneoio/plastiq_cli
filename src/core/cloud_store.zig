const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c.zig");
const pcm = @import("pcm.zig");
const track_mod = @import("track.zig");
const cloud_api = @import("cloud_api.zig");
const models = @import("models.zig");
const MixLog = @import("mix_log.zig").MixLog;

/// Gives an access token valid now, owned by the caller; null when signed out.
pub const TokenFn = *const fn (ctx: ?*anyopaque, gpa: Allocator) anyerror!?[]u8;

pub const FetchResult = struct {
    duration_frames: ?u64,
    info: ?SongInfoOwned = null,
};

pub const SongInfoOwned = struct {
    arena: std.heap.ArenaAllocator,
    info: models.SongInfo,
    pub fn deinit(self: *SongInfoOwned) void {
        self.arena.deinit();
    }
};

pub const CloudStore = struct {
    gpa: Allocator,
    io: Io,
    api: *cloud_api.Api,
    dir: []u8,
    limit: u64,
    token_ctx: ?*anyopaque,
    token_fn: TokenFn,
    log: ?*MixLog,
    mutex: Io.Mutex = .init,
    part_counter: u32 = 0,
    running: std.StringHashMapUnmanaged(void) = .empty,

    pub fn open(gpa: Allocator, io: Io, api: *cloud_api.Api, cache_dir: []const u8, limit: u64, token_ctx: ?*anyopaque, token_fn: TokenFn, log: ?*MixLog) !*CloudStore {
        const self = try gpa.create(CloudStore);
        errdefer gpa.destroy(self);
        const dir = try std.fs.path.join(gpa, &.{ cache_dir, "cloud" });
        errdefer gpa.free(dir);
        try Io.Dir.cwd().createDirPath(io, dir);
        self.* = .{ .gpa = gpa, .io = io, .api = api, .dir = dir, .limit = limit, .token_ctx = token_ctx, .token_fn = token_fn, .log = log };
        self.cleanUp();
        return self;
    }

    pub fn deinit(self: *CloudStore) void {
        self.running.deinit(self.gpa);
        self.gpa.free(self.dir);
        self.gpa.destroy(self);
    }

    fn cleanUp(self: *CloudStore) void {
        var d = Io.Dir.cwd().openDir(self.io, self.dir, .{ .iterate = true }) catch return;
        defer d.close(self.io);
        var it = d.iterate();
        while (it.next(self.io) catch null) |e| {
            if (e.kind == .file and std.mem.endsWith(u8, e.name, ".part")) d.deleteFile(self.io, e.name) catch {};
        }
    }

    pub fn trackIdOf(self: *CloudStore, slug: []const u8) ![]u8 {
        const raw = try track_mod.trackIdOf(self.gpa, slug);
        defer self.gpa.free(raw);
        return std.fmt.allocPrint(self.gpa, "c{s}", .{raw});
    }

    pub fn pathOf(self: *CloudStore, id: []const u8) ![]u8 {
        return std.fs.path.join(self.gpa, &.{ self.dir, id });
    }

    pub fn missing(self: *CloudStore, id: []const u8) bool {
        const p = self.pathOf(id) catch return true;
        defer self.gpa.free(p);
        _ = Io.Dir.cwd().statFile(self.io, p, .{}) catch return true;
        return false;
    }

    fn metaPath(self: *CloudStore, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.gpa, "{s}.json", .{path});
    }

    fn readMeta(self: *CloudStore, path: []const u8) ?u64 {
        const mp = self.metaPath(path) catch return null;
        defer self.gpa.free(mp);
        const bytes = Io.Dir.cwd().readFileAlloc(self.io, mp, self.gpa, .limited(4096)) catch return null;
        defer self.gpa.free(bytes);
        const M = struct { durationUs: i64 };
        var parsed = std.json.parseFromSlice(M, self.gpa, bytes, .{ .ignore_unknown_fields = true }) catch return null;
        defer parsed.deinit();
        return pcm.samplesOf(parsed.value.durationUs);
    }

    fn probe(self: *CloudStore, path: []const u8) ?u64 {
        const z = self.gpa.dupeSentinel(u8, path, 0) catch return null;
        defer self.gpa.free(z);
        const n = c.pq_probe_frames(z.ptr);
        return if (n >= 0) @intCast(n) else null;
    }

    fn msSince(self: *CloudStore, start: Io.Timestamp) i64 {
        return start.durationTo(Io.Clock.awake.now(self.io)).toMilliseconds();
    }

    /// Makes the song a local file; returns its length. Errors mean the song could not be loaded.
    pub fn fetch(self: *CloudStore, slug: []const u8, title: []const u8) !FetchResult {
        const id = try self.trackIdOf(slug);
        defer self.gpa.free(id);
        const path = try self.pathOf(id);
        defer self.gpa.free(path);
        if (!self.missing(id)) {
            if (Io.Dir.cwd().openFile(self.io, path, .{})) |f| {
                f.setTimestampsNow(self.io) catch {};
                f.close(self.io);
            } else |_| {}
            return .{ .duration_frames = self.readMeta(path) orelse self.probe(path) };
        }
        return self.load(slug, title, id, path) catch |e| {
            if (self.log) |l| {
                if (e == error.HttpStatus) {
                    l.add("Cannot load \"{s}\": HTTP {d}", .{ title, self.api.status });
                } else {
                    l.add("Cannot load \"{s}\": {s}", .{ title, self.reason(e) });
                }
            }
            return error.SongUnavailable;
        };
    }

    fn reason(_: *CloudStore, e: anyerror) []const u8 {
        return switch (e) {
            error.HttpStatus => "HTTP error",
            error.NotSignedIn => "not signed in",
            error.NoFile => "the song has no file",
            error.IncompleteFile => "the file is incomplete",
            else => @errorName(e),
        };
    }

    fn load(self: *CloudStore, slug: []const u8, title: []const u8, id: []const u8, path: []const u8) !FetchResult {
        const t0 = Io.Clock.awake.now(self.io);
        const token = (try self.token_fn(self.token_ctx, self.gpa)) orelse return error.NotSignedIn;
        defer self.gpa.free(token);
        var details = try self.api.details(token, slug);
        defer details.deinit();
        const asked = self.msSince(t0);
        self.mutex.lockUncancelable(self.io);
        self.part_counter += 1;
        const n = self.part_counter;
        self.mutex.unlock(self.io);
        const part = try std.fmt.allocPrint(self.gpa, "{s}.{d}.part", .{ path, n });
        defer self.gpa.free(part);
        errdefer Io.Dir.cwd().deleteFile(self.io, part) catch {};
        const bytes = try self.api.download(token, slug, details.file_slug, part);
        const total_ms = self.msSince(t0);
        const frames = self.probe(part);
        if (frames) |fr| {
            const mp = try self.metaPath(path);
            defer self.gpa.free(mp);
            const body = try std.fmt.allocPrint(self.gpa, "{{\"durationUs\": {d}}}", .{pcm.durationOf(fr)});
            defer self.gpa.free(body);
            Io.Dir.cwd().writeFile(self.io, .{ .sub_path = mp, .data = body }) catch {};
        }
        try Io.Dir.rename(.cwd(), part, .cwd(), path, self.io);
        if (self.log) |l| l.add("Loaded \"{s}\" ({s}): details {d} ms, {d:.1} MB in {d} ms", .{
            title,
            details.kind,
            asked,
            @as(f64, @floatFromInt(bytes)) / 1048576.0,
            total_ms,
        });
        var result = FetchResult{ .duration_frames = frames };
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        if (models.songInfoFromAnalysis(arena.allocator(), details.add_info)) |info| {
            result.info = .{ .arena = arena, .info = info };
        } else arena.deinit();
        self.trim(id);
        return result;
    }

    /// Removes songs not played for the longest until the cache fits the limit.
    fn trim(self: *CloudStore, newest_id: []const u8) void {
        var d = Io.Dir.cwd().openDir(self.io, self.dir, .{ .iterate = true }) catch return;
        defer d.close(self.io);
        const Entry = struct { name: []u8, size: u64, mtime: i96 };
        var files: std.ArrayList(Entry) = .empty;
        defer {
            for (files.items) |f| self.gpa.free(f.name);
            files.deinit(self.gpa);
        }
        var total: u64 = 0;
        var it = d.iterate();
        while (it.next(self.io) catch null) |e| {
            if (e.kind != .file or std.mem.endsWith(u8, e.name, ".json")) continue;
            const st = d.statFile(self.io, e.name, .{}) catch continue;
            total += st.size;
            if (std.mem.eql(u8, e.name, newest_id) or std.mem.endsWith(u8, e.name, ".part")) continue;
            const name = self.gpa.dupe(u8, e.name) catch continue;
            files.append(self.gpa, .{ .name = name, .size = st.size, .mtime = st.mtime.nanoseconds }) catch {
                self.gpa.free(name);
                continue;
            };
        }
        std.mem.sort(Entry, files.items, {}, struct {
            fn lt(_: void, a: Entry, b: Entry) bool {
                return a.mtime < b.mtime;
            }
        }.lt);
        for (files.items) |f| {
            if (total <= self.limit) break;
            d.deleteFile(self.io, f.name) catch continue;
            total -= f.size;
            var mb: [256]u8 = undefined;
            if (std.fmt.bufPrint(&mb, "{s}.json", .{f.name})) |m| d.deleteFile(self.io, m) catch {} else |_| {}
        }
    }

    pub fn clear(self: *CloudStore) void {
        Io.Dir.cwd().deleteTree(self.io, self.dir) catch {};
        Io.Dir.cwd().createDirPath(self.io, self.dir) catch {};
    }
};

const ts = @import("test_server.zig");
const http = @import("http.zig");

const Fake = struct {
    status_files: u16 = 200,
    short: bool = false,

    fn handle(ctx: ?*anyopaque, req: *const ts.Req) ts.Reply {
        const self: *Fake = @ptrCast(@alignCast(ctx.?));
        if (std.mem.indexOf(u8, req.target, "/files/") != null) {
            if (self.status_files != 200) return .{ .status = self.status_files };
            return .{ .body = "RIFFxxxx" };
        }
        return .{ .body = "{\"payload\":{\"docData\":{\"uploadedFiles\":[{\"id\":\"f-opus\",\"type\":\"opus\"}]}}}" };
    }
};

fn tokenFn(_: ?*anyopaque, gpa: Allocator) anyerror!?[]u8 {
    return try gpa.dupe(u8, "t");
}

fn setup(gpa: Allocator, io: Io, srv: *ts.Server, h: **http.Client, api: *cloud_api.Api, cache: []const u8, limit: u64, log: *MixLog) !*CloudStore {
    h.* = try http.Client.init(gpa, io, null, "Plastiq/1.0.0");
    api.* = .{ .gpa = gpa, .http = h.*, .base = try srv.url(gpa, "") };
    return CloudStore.open(gpa, io, api, cache, limit, null, tokenFn, log);
}

test "fetch loads the file once, trims old songs, cleans parts" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fake = Fake{};
    const srv = try ts.Server.start(gpa, io, Fake.handle, &fake);
    defer srv.stop();
    const cache = "/tmp/pq-cloudstore-test";
    defer Io.Dir.cwd().deleteTree(io, cache) catch {};
    try Io.Dir.cwd().createDirPath(io, cache ++ "/cloud");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = cache ++ "/cloud/old.1.part", .data = "x" });
    var log = try MixLog.init(gpa, io, null);
    defer log.deinit();
    var h: *http.Client = undefined;
    var api: cloud_api.Api = undefined;
    const store = try setup(gpa, io, srv, &h, &api, cache, 20, &log);
    defer {
        store.deinit();
        gpa.free(api.base);
        h.deinit();
    }
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, cache ++ "/cloud/old.1.part", .{}));

    const id_a = try store.trackIdOf("a");
    defer gpa.free(id_a);
    try std.testing.expect(store.missing(id_a));
    const before = srv.requestCount();
    _ = try store.fetch("a", "Song A");
    try std.testing.expect(!store.missing(id_a));
    try std.testing.expectEqual(before + 2, srv.requestCount());
    _ = try store.fetch("a", "Song A");
    try std.testing.expectEqual(before + 2, srv.requestCount());
    const p = try store.pathOf(id_a);
    defer gpa.free(p);
    const data = try Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(100));
    defer gpa.free(data);
    try std.testing.expectEqualStrings("RIFFxxxx", data);

    try io.sleep(.fromMilliseconds(30), .awake);
    _ = try store.fetch("b", "Song B");
    _ = try store.fetch("c", "Song C");
    const id_b = try store.trackIdOf("b");
    defer gpa.free(id_b);
    const id_c = try store.trackIdOf("c");
    defer gpa.free(id_c);
    try std.testing.expect(store.missing(id_a));
    try std.testing.expect(!store.missing(id_c));
    try std.testing.expect(std.mem.indexOf(u8, log.lines.items[0], "Loaded \"Song A\" (opus)") != null);
}

test "a failed download leaves nothing behind and can be tried again" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fake = Fake{ .status_files = 500 };
    const srv = try ts.Server.start(gpa, io, Fake.handle, &fake);
    defer srv.stop();
    const cache = "/tmp/pq-cloudstore-test2";
    defer Io.Dir.cwd().deleteTree(io, cache) catch {};
    var log = try MixLog.init(gpa, io, null);
    defer log.deinit();
    var h: *http.Client = undefined;
    var api: cloud_api.Api = undefined;
    const store = try setup(gpa, io, srv, &h, &api, cache, 1 << 30, &log);
    defer {
        store.deinit();
        gpa.free(api.base);
        h.deinit();
    }
    try std.testing.expectError(error.SongUnavailable, store.fetch("a", "Song A"));
    var d = try Io.Dir.cwd().openDir(io, cache ++ "/cloud", .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    try std.testing.expect((try it.next(io)) == null);
    fake.status_files = 200;
    _ = try store.fetch("a", "Song A");
    const id = try store.trackIdOf("a");
    defer gpa.free(id);
    try std.testing.expect(!store.missing(id));
}
