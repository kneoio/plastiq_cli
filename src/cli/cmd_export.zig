const std = @import("std");
const core = @import("plastiq_core");
const main = @import("main.zig");
const services = @import("services.zig");
const cmd_play = @import("cmd_play.zig");
const cmd_library = @import("cmd_library.zig");

const usage = "usage: plastiq export <items>... -o out.wav [--mix-chance 1.0] [--shuffle]\n";
const planner = core.planner;

const Ctx = struct {
    items: []const *core.player.Item,
    mgr: *core.transition_manager.Manager,
    chance: *core.mix_chance.MixChance,
    used: usize = 0,

    fn transitionFor(self: *Ctx, a: usize, c: usize) ?planner.Transition {
        const ia = self.items[a];
        const ic = self.items[c];
        if (std.mem.eql(u8, ia.id, ic.id)) return null;
        const t = self.mgr.lookup(ia.id, ic.id) orelse return null;
        if (!self.chance.allows(ia.id, ia.title, ic.id, ic.title)) return null;
        return .{ .a_start = t.aStartFrames(), .duration = t.durationFrames(), .c_resume = t.cResumeFrames() };
    }
};

fn waitDone(io: std.Io, s: *core.pcm_store.PcmSource) !void {
    while (!s.isDone()) try io.sleep(.fromMilliseconds(20), .awake);
    if (s.hasFailed()) return error.SongUnavailable;
}

pub fn run(ctx: *main.Ctx, args: []const []const u8) !u8 {
    const gpa = ctx.gpa;
    var opts = cmd_play.parseOptions(gpa, args) catch |e| {
        try ctx.err.print("plastiq: bad export arguments: {s}\n", .{@errorName(e)});
        return 2;
    };
    defer gpa.free(opts.items);
    defer opts.filter.deinit(gpa);
    const out_path = opts.output orelse {
        try ctx.err.writeAll(usage);
        return 2;
    };
    if (opts.items.len == 0) {
        try ctx.err.writeAll(usage);
        return 2;
    }

    const svc = try services.Services.create(ctx);
    defer svc.destroy();
    if (!svc.session.signedIn()) return cmd_library.signedOut(ctx);
    var svc_opt: ?*services.Services = svc;
    const store = try core.pcm_store.Store.init(gpa, ctx.io, ctx.dirs.cache, svc.loaded.effective.pcm_cache_limit);
    defer store.deinit();

    var item_list: std.ArrayList(*core.player.Item) = .empty;
    defer {
        for (item_list.items) |it| core.player.Player.destroyItem(gpa, it);
        item_list.deinit(gpa);
    }
    const built = cmd_play.buildItems(ctx, opts, &item_list, &svc_opt) catch |e| {
        try ctx.err.print("plastiq: cannot read items: {s}\n", .{@errorName(e)});
        return 1;
    };
    if (built != 0) return built;
    if (item_list.items.len == 0) {
        try ctx.err.writeAll("plastiq: nothing to export\n");
        return 1;
    }
    if (opts.shuffle) {
        var seed: [8]u8 = undefined;
        ctx.io.random(&seed);
        var rng = std.Random.DefaultPrng.init(std.mem.readInt(u64, &seed, .little));
        rng.random().shuffle(*core.player.Item, item_list.items);
    }

    const chance_value = opts.mix_chance orelse 1.0;
    var stack = try cmd_play.MixStack.create(ctx, svc, store, chance_value);
    defer stack.destroy();
    const be = stack.backend.backend();

    var sources: std.ArrayList(*core.pcm_store.PcmSource) = .empty;
    defer sources.deinit(gpa);
    var skipped: usize = 0;
    {
        var k: usize = 0;
        while (k < item_list.items.len) {
            const it = item_list.items[k];
            if (be.source(be.ctx, core.player.Player.songOf(it))) |src| {
                try sources.append(gpa, src);
                k += 1;
            } else |_| {
                try ctx.err.print("plastiq: cannot load \"{s}\", left out\n", .{it.title});
                core.player.Player.destroyItem(gpa, item_list.orderedRemove(k));
                skipped += 1;
            }
        }
    }
    const items = item_list.items;
    if (items.len == 0) {
        try ctx.err.writeAll("plastiq: nothing to export\n");
        return 1;
    }

    var asked: usize = 0;
    for (0..items.len -| 1) |k| {
        const a = items[k];
        const c = items[k + 1];
        if (std.mem.eql(u8, a.id, c.id)) continue;
        if (!stack.chance.allows(a.id, a.title, c.id, c.title)) continue;
        stack.mgr.request(core.player.Player.songOf(a), core.player.Player.songOf(c));
        asked += 1;
    }
    var shown: usize = std.math.maxInt(usize);
    while (true) {
        const left = stack.mgr.pendingCount();
        if (left == 0) break;
        if (left != shown) {
            shown = left;
            try ctx.err.print("mixes: {d}/{d} done\n", .{ asked -| left, asked });
        }
        try ctx.io.sleep(.fromMilliseconds(100), .awake);
    }

    var cx = Ctx{ .items = items, .mgr = stack.mgr, .chance = &stack.chance };
    var failed_mixes: usize = 0;
    for (0..items.len -| 1) |k| {
        if (stack.mgr.status(items[k].id, items[k + 1].id)) |st| {
            if (st == .failed) {
                failed_mixes += 1;
                try ctx.err.print("plastiq: mix failed, joined without it: \"{s}\" -> \"{s}\"\n", .{ items[k].title, items[k + 1].title });
            }
        }
    }
    const order = try gpa.alloc(usize, items.len);
    defer gpa.free(order);
    for (order, 0..) |*o, k| o.* = k;
    const segs = try planner.planSegments(gpa, order, 0, &cx, Ctx.transitionFor);
    defer gpa.free(segs);

    var readers: std.ArrayList(*core.pcm_store.PcmSource) = .empty;
    defer readers.deinit(gpa);
    var total: u64 = 0;
    var mixes_made: usize = 0;
    for (segs) |seg| {
        if (seg.clip) |_| {
            const a = items[seg.track_index];
            const c = items[seg.to_index.?];
            const t = stack.mgr.lookup(a.id, c.id).?;
            var idb: [700]u8 = undefined;
            const id = try std.fmt.bufPrint(&idb, "mix_{s}__{s}_{d}_{d}", .{ a.id, c.id, t.a_start_us, t.duration_us });
            const src = try store.acquire(id, t.clip_path);
            waitDone(ctx.io, src) catch {
                try ctx.err.print("plastiq: cannot read a mix, aborting\n", .{});
                return 1;
            };
            try readers.append(gpa, src);
            total += src.totalFrames() orelse 0;
            mixes_made += 1;
        } else {
            const src = sources.items[indexOfItem(items, items[seg.track_index])];
            try readers.append(gpa, src);
            const end = seg.end orelse (src.totalFrames() orelse 0);
            total += end -| seg.start;
        }
    }
    if (total > core.pcm.max_wav_frames) {
        try ctx.err.writeAll("plastiq: the result would be over 4 GiB, which a WAV file cannot hold\n");
        return 1;
    }

    if (std.fs.path.dirname(out_path)) |d| try std.Io.Dir.cwd().createDirPath(ctx.io, d);
    const part = try std.fmt.allocPrint(gpa, "{s}.part", .{out_path});
    defer gpa.free(part);
    {
        const f = try std.Io.Dir.cwd().createFile(ctx.io, part, .{ .truncate = true });
        defer f.close(ctx.io);
        errdefer std.Io.Dir.cwd().deleteFile(ctx.io, part) catch {};
        const header = core.pcm.wavHeader(total);
        try f.writeStreamingAll(ctx.io, &header);
        const buf = try gpa.alloc(i16, 16384 * 2);
        defer gpa.free(buf);
        var written: u64 = 0;
        for (segs, readers.items) |seg, src| {
            var at = seg.start;
            const end: u64 = if (seg.clip != null) (src.totalFrames() orelse 0) else (seg.end orelse (src.totalFrames() orelse 0));
            if (seg.clip != null) at = 0;
            while (at < end) {
                const want: usize = @intCast(@min(@as(u64, 16384), end - at));
                const n = src.readFrames(buf[0 .. want * 2], at);
                if (n == 0) break;
                try f.writeStreamingAll(ctx.io, std.mem.sliceAsBytes(buf[0 .. n * 2]));
                at += n;
                written += n;
            }
        }
        if (written != total) {
            std.Io.Dir.cwd().deleteFile(ctx.io, part) catch {};
            try ctx.err.writeAll("plastiq: a piece could not be read, nothing written\n");
            return 1;
        }
    }
    try std.Io.Dir.rename(.cwd(), part, .cwd(), out_path, ctx.io);

    const secs = total / core.pcm.rate;
    if (ctx.global.json) {
        try ctx.out.print("{{\"songs\":{d},\"mixes\":{d},\"mixesFailed\":{d},\"skipped\":{d},\"seconds\":{d},\"file\":{f}}}\n", .{ items.len, mixes_made, failed_mixes, skipped, secs, std.json.fmt(out_path, .{}) });
    } else {
        try ctx.out.print("wrote {s}: {d} songs, {d} mixes, {d} mixes failed, {d} left out, {d}:{d:0>2}:{d:0>2}\n", .{ out_path, items.len, mixes_made, failed_mixes, skipped, secs / 3600, (secs / 60) % 60, secs % 60 });
    }
    return 0;
}

fn indexOfItem(items: []const *core.player.Item, it: *core.player.Item) usize {
    for (items, 0..) |x, i| if (x == it) return i;
    return 0;
}
