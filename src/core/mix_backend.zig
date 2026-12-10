const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const tm = @import("transition_manager.zig");
const MixClient = @import("mix_client.zig").MixClient;
const Mix = @import("mix_transition.zig").Mix;
const Excerpt = @import("excerpt.zig").Excerpt;
const Session = @import("session.zig").Session;
const pcm_store = @import("pcm_store.zig");
const Store = pcm_store.Store;
const PcmSource = pcm_store.PcmSource;
const CloudStore = @import("cloud_store.zig").CloudStore;

const FetchCtx = struct {
    store: *CloudStore,
    slug: []const u8,
    title: []const u8,
};

pub const Real = struct {
    gpa: Allocator,
    io: Io,
    store: *Store,
    cloud: ?*CloudStore,
    client: *MixClient,
    session: *Session,
    arena: std.heap.ArenaAllocator,
    mutex: Io.Mutex = .init,

    pub fn init(gpa: Allocator, io: Io, store: *Store, cloud: ?*CloudStore, client: *MixClient, session: *Session) Real {
        return .{ .gpa = gpa, .io = io, .store = store, .cloud = cloud, .client = client, .session = session, .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *Real) void {
        self.arena.deinit();
    }

    pub fn backend(self: *Real) tm.Backend {
        return .{ .ctx = self, .bySongs = bySongs, .byExcerpts = byExcerpts, .source = source, .lastStatus = lastStatus, .lastError = lastError };
    }

    fn token(self: *Real) ![]u8 {
        return (try self.session.accessTokenOwned(self.gpa)) orelse error.NotSignedIn;
    }

    fn bySongs(ctx: ?*anyopaque, slug_a: []const u8, slug_c: []const u8, clip_path: []const u8, analyze: []const u8) anyerror!*Mix {
        const self: *Real = @ptrCast(@alignCast(ctx.?));
        const t = try self.token();
        defer self.gpa.free(t);
        return self.client.mixSongs(t, slug_a, slug_c, clip_path, analyze);
    }

    fn byExcerpts(ctx: ?*anyopaque, a: Excerpt, c: Excerpt, clip_path: []const u8, analyze: []const u8) anyerror!*Mix {
        const self: *Real = @ptrCast(@alignCast(ctx.?));
        const t = try self.token();
        defer self.gpa.free(t);
        return self.client.mix(t, a, c, clip_path, analyze);
    }

    fn fetchRun(ctx: ?*anyopaque) anyerror!void {
        const f: *FetchCtx = @ptrCast(@alignCast(ctx.?));
        var res = try f.store.fetch(f.slug, f.title);
        if (res.info) |*i| i.deinit();
    }

    fn source(ctx: ?*anyopaque, song: tm.Song) anyerror!*PcmSource {
        const self: *Real = @ptrCast(@alignCast(ctx.?));
        var fetch: ?pcm_store.Fetch = null;
        if (song.slug) |slug| {
            if (self.cloud) |cs| {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                const a = self.arena.allocator();
                const f = try a.create(FetchCtx);
                f.* = .{ .store = cs, .slug = try a.dupe(u8, slug), .title = try a.dupe(u8, song.title) };
                fetch = .{ .ctx = f, .run = fetchRun };
            }
        }
        const s = try self.store.acquireWith(song.id, song.path, fetch);
        while (!s.isDone()) try self.io.sleep(.fromMilliseconds(20), .awake);
        if (s.hasFailed()) return error.SongUnavailable;
        return s;
    }

    fn lastStatus(ctx: ?*anyopaque) u16 {
        const self: *Real = @ptrCast(@alignCast(ctx.?));
        return self.client.status;
    }

    fn lastError(ctx: ?*anyopaque) []const u8 {
        const self: *Real = @ptrCast(@alignCast(ctx.?));
        return self.client.lastErrorBody();
    }
};
