const std = @import("std");
const core = @import("plastiq_core");
const main = @import("main.zig");
const services = @import("services.zig");
const cmd_auth = @import("cmd_auth.zig");

pub const Filter = struct {
    tempos: std.ArrayList(core.song_filter.Tempo) = .empty,
    moods: std.ArrayList([]const u8) = .empty,
    genres: std.ArrayList([]const u8) = .empty,

    pub fn deinit(self: *Filter, gpa: std.mem.Allocator) void {
        self.tempos.deinit(gpa);
        self.moods.deinit(gpa);
        self.genres.deinit(gpa);
    }

    pub fn view(self: *const Filter) core.song_filter.SongFilter {
        return .{ .tempos = self.tempos.items, .moods = self.moods.items, .genres = self.genres.items };
    }

    /// True when `args[i.*]` was a filter flag and has been consumed.
    pub fn take(self: *Filter, gpa: std.mem.Allocator, args: []const []const u8, i: *usize) !bool {
        const a = args[i.*];
        const is_tempo = std.mem.eql(u8, a, "--tempo");
        const is_mood = std.mem.eql(u8, a, "--mood");
        const is_genre = std.mem.eql(u8, a, "--genre");
        if (!is_tempo and !is_mood and !is_genre) return false;
        i.* += 1;
        if (i.* >= args.len) return error.MissingValue;
        var it = std.mem.splitScalar(u8, args[i.*], ',');
        while (it.next()) |raw| {
            const v = std.mem.trim(u8, raw, " ");
            if (v.len == 0) continue;
            if (is_tempo) {
                const t = std.meta.stringToEnum(core.song_filter.Tempo, v) orelse return error.InvalidValue;
                try self.tempos.append(gpa, t);
            } else if (is_mood) {
                try self.moods.append(gpa, v);
            } else try self.genres.append(gpa, v);
        }
        return true;
    }
};

fn joinTags(gpa: std.mem.Allocator, tags: []const core.models.CloudTag) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (tags, 0..) |t, i| {
        if (i > 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, t.name);
    }
    return out.toOwnedSlice(gpa);
}

pub fn signedOut(ctx: *main.Ctx) !u8 {
    try ctx.err.writeAll("plastiq: not signed in (run `plastiq login`)\n");
    return cmd_auth.exit_signed_out;
}

const ListError = error{ SignedOut, Failed };

pub fn fetchList(ctx: *main.Ctx, svc: *services.Services) ListError!core.cloud_api.Listing {
    const token = svc.session.accessTokenOwned(ctx.gpa) catch |e| {
        ctx.err.print("plastiq: cannot renew the session: {s}\n", .{@errorName(e)}) catch {};
        return error.Failed;
    } orelse return error.SignedOut;
    defer ctx.gpa.free(token);
    return svc.api.list(token) catch |e| {
        if (e == error.HttpStatus) {
            ctx.err.print("plastiq: library request failed: HTTP {d}\n", .{svc.api.status}) catch {};
        } else ctx.err.print("plastiq: library request failed: {s}\n", .{@errorName(e)}) catch {};
        return error.Failed;
    };
}

pub fn run(ctx: *main.Ctx, args: []const []const u8) !u8 {
    const gpa = ctx.gpa;
    if (args.len > 0 and std.mem.eql(u8, args[0], "get")) return get(ctx, args[1..]);
    var filter = Filter{};
    defer filter.deinit(gpa);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const took = filter.take(gpa, args, &i) catch |e| {
            try ctx.err.print("plastiq: bad library arguments: {s}\n", .{@errorName(e)});
            return 2;
        };
        if (!took) {
            try ctx.err.print("plastiq: unknown argument '{s}'\n", .{args[i]});
            return 2;
        }
    }
    const svc = try services.Services.create(ctx);
    defer svc.destroy();
    var listing = fetchList(ctx, svc) catch |e| return if (e == error.SignedOut) signedOut(ctx) else 1;
    defer listing.deinit();
    const f = filter.view();
    var first = true;
    if (ctx.global.json) try ctx.out.writeAll("[");
    for (listing.songs) |s| {
        if (!f.matches(s.info)) continue;
        const genres = try joinTags(gpa, s.genres);
        defer gpa.free(genres);
        const labels = try joinTags(gpa, s.labels);
        defer gpa.free(labels);
        if (ctx.global.json) {
            if (!first) try ctx.out.writeAll(",");
            try ctx.out.print("{f}", .{std.json.fmt(.{
                .slug = s.slug,
                .title = s.title,
                .artist = s.artist,
                .bpm = if (s.info) |x| @as(?f64, x.bpm) else null,
                .key = if (s.info) |x| @as(?[]const u8, x.key) else null,
                .scale = if (s.info) |x| @as(?[]const u8, x.scale) else null,
                .camelot = if (s.info) |x| @as(?[]const u8, x.camelot) else null,
                .genres = genres,
                .labels = labels,
            }, .{})});
        } else if (s.info) |x| {
            try ctx.out.print("{s}\t{s}\t{s}\t{d:.0}\t{s} {s} {s}\t{s}\t{s}\n", .{ s.slug, s.title, s.artist, x.bpm, x.key, x.scale, x.camelot, genres, labels });
        } else {
            try ctx.out.print("{s}\t{s}\t{s}\t-\t-\t{s}\t{s}\n", .{ s.slug, s.title, s.artist, genres, labels });
        }
        first = false;
    }
    if (ctx.global.json) try ctx.out.writeAll("]\n");
    return 0;
}

fn get(ctx: *main.Ctx, args: []const []const u8) !u8 {
    if (args.len != 1) {
        try ctx.err.writeAll("usage: plastiq library get <slug>\n");
        return 2;
    }
    const svc = try services.Services.create(ctx);
    defer svc.destroy();
    if (!svc.session.signedIn()) return signedOut(ctx);
    const store = try svc.cloudStore(ctx.io);
    var res = store.fetch(args[0], args[0]) catch |e| switch (e) {
        error.SongUnavailable => {
            try ctx.err.print("plastiq: cannot load '{s}' (see `plastiq log`)\n", .{args[0]});
            return 1;
        },
        else => return e,
    };
    if (res.info) |*i| i.deinit();
    const id = try store.trackIdOf(args[0]);
    defer ctx.gpa.free(id);
    const path = try store.pathOf(id);
    defer ctx.gpa.free(path);
    const secs: ?f64 = if (res.duration_frames) |d| core.pcm.framesToSeconds(d) else null;
    if (ctx.global.json) {
        try ctx.out.print("{f}\n", .{std.json.fmt(.{ .slug = args[0], .path = path, .duration_s = secs }, .{})});
    } else if (secs) |sv| {
        const total: u64 = @intFromFloat(@round(sv));
        try ctx.out.print("{s}\n{d}:{d:0>2}\n", .{ path, total / 60, total % 60 });
    } else try ctx.out.print("{s}\n", .{path});
    return 0;
}
