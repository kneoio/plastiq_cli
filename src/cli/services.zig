const std = @import("std");
const core = @import("plastiq_core");
const main = @import("main.zig");

pub const Services = struct {
    loaded: core.config.Loaded,
    http: *core.http.Client,
    auth: core.auth.Client,
    session: core.session.Session,
    session_path: []u8,
    api: core.cloud_api.Api,
    log: core.mix_log.MixLog,
    cloud: ?*core.cloud_store.CloudStore = null,
    cache_dir: []u8,
    gpa: std.mem.Allocator,
    err: *std.Io.Writer,

    fn trace(ctx: ?*anyopaque, line: []const u8) void {
        const w: *std.Io.Writer = @ptrCast(@alignCast(ctx.?));
        w.print("[http] {s}\n", .{line}) catch {};
        w.flush() catch {};
    }

    pub fn create(ctx: *main.Ctx) !*Services {
        const gpa = ctx.gpa;
        const self = try gpa.create(Services);
        errdefer gpa.destroy(self);
        self.gpa = gpa;
        self.err = ctx.err;
        const cfg_path = try ctx.dirs.configFile(gpa);
        defer gpa.free(cfg_path);
        self.loaded = try core.config.load(gpa, ctx.io, cfg_path, ctx.env);
        errdefer self.loaded.deinit();
        const c = self.loaded.effective;
        self.http = try core.http.Client.init(gpa, ctx.io, ctx.env, c.user_agent);
        errdefer self.http.deinit();
        if (ctx.global.verbose) {
            self.http.trace = trace;
            self.http.trace_ctx = ctx.err;
        }
        self.auth = .{ .gpa = gpa, .http = self.http, .ep = .{
            .datanest = c.datanest_base,
            .keycloak = c.keycloak_base,
            .client_id = c.auth_client_id,
        } };
        self.session_path = try ctx.dirs.sessionFile(gpa);
        errdefer gpa.free(self.session_path);
        self.session = try core.session.Session.init(gpa, ctx.io, self.session_path, &self.auth);
        errdefer self.session.deinit();
        self.api = .{ .gpa = gpa, .http = self.http, .base = c.datanest_base };
        const log_path = try std.fs.path.join(gpa, &.{ ctx.dirs.state, "mix.log" });
        defer gpa.free(log_path);
        self.log = try core.mix_log.MixLog.init(gpa, ctx.io, log_path);
        errdefer self.log.deinit();
        self.cache_dir = try gpa.dupe(u8, ctx.dirs.cache);
        self.cloud = null;
        return self;
    }

    pub fn cloudStore(self: *Services, io: std.Io) !*core.cloud_store.CloudStore {
        if (self.cloud) |c| return c;
        self.cloud = try core.cloud_store.CloudStore.open(self.gpa, io, &self.api, self.cache_dir, self.loaded.effective.cloud_cache_limit, &self.session, core.session.Session.tokenFn, &self.log);
        return self.cloud.?;
    }

    pub fn destroy(self: *Services) void {
        if (self.cloud) |c| c.deinit();
        self.gpa.free(self.cache_dir);
        self.log.deinit();
        self.session.deinit();
        self.gpa.free(self.session_path);
        self.http.deinit();
        self.loaded.deinit();
        self.gpa.destroy(self);
    }
};
