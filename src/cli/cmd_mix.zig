const std = @import("std");
const core = @import("plastiq_core");
const main = @import("main.zig");
const services = @import("services.zig");
const cmd_play = @import("cmd_play.zig");
const cmd_library = @import("cmd_library.zig");
const term_mod = @import("term.zig");

const usage = "usage: plastiq mix <a> <c> [--preview] [-o out.wav]   (items are files or mixpla:<slug>)\n";
const preview_seconds: u64 = 10;

fn waitDone(io: std.Io, s: *core.pcm_store.PcmSource) !void {
    while (!s.isDone()) try io.sleep(.fromMilliseconds(10), .awake);
    if (s.hasFailed()) return error.SongUnavailable;
}

fn readRange(gpa: std.mem.Allocator, src: *core.pcm_store.PcmSource, from: u64, to: u64, out: *std.ArrayList(i16)) !void {
    var buf: [8192]i16 = undefined;
    var at = from;
    while (at < to) {
        const want: usize = @intCast(@min(@as(u64, buf.len / 2), to - at));
        const n = src.readFrames(buf[0 .. want * 2], at);
        if (n == 0) break;
        try out.appendSlice(gpa, buf[0 .. n * 2]);
        at += n;
    }
}

fn makeItem(ctx: *main.Ctx, svc: *services.Services, spec: []const u8) !*core.player.Item {
    if (std.mem.startsWith(u8, spec, "mixpla:")) {
        const store = try svc.cloudStore(ctx.io);
        const slug = spec["mixpla:".len..];
        return core.player.Player.makeCloudItem(ctx.gpa, store, slug, slug, "");
    }
    std.Io.Dir.cwd().access(ctx.io, spec, .{}) catch return error.ItemNotFound;
    return core.player.Player.makeItem(ctx.gpa, spec);
}

pub fn run(ctx: *main.Ctx, args: []const []const u8) !u8 {
    const gpa = ctx.gpa;
    var specs: [2][]const u8 = undefined;
    var n_specs: usize = 0;
    var preview = false;
    var out_path: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--preview")) {
            preview = true;
        } else if (std.mem.eql(u8, a, "-o")) {
            i += 1;
            if (i >= args.len) {
                try ctx.err.writeAll(usage);
                return 2;
            }
            out_path = args[i];
        } else if (std.mem.startsWith(u8, a, "-") and a.len > 1) {
            try ctx.err.writeAll(usage);
            return 2;
        } else {
            if (n_specs >= 2) {
                try ctx.err.writeAll(usage);
                return 2;
            }
            specs[n_specs] = a;
            n_specs += 1;
        }
    }
    if (n_specs != 2) {
        try ctx.err.writeAll(usage);
        return 2;
    }

    const svc = try services.Services.create(ctx);
    defer svc.destroy();
    if (!svc.session.signedIn()) return cmd_library.signedOut(ctx);

    const store = try core.pcm_store.Store.init(gpa, ctx.io, ctx.dirs.cache, svc.loaded.effective.pcm_cache_limit);
    defer store.deinit();

    var items: [2]*core.player.Item = undefined;
    var made: usize = 0;
    defer for (items[0..made]) |it| core.player.Player.destroyItem(gpa, it);
    for (specs) |sp| {
        items[made] = makeItem(ctx, svc, sp) catch |e| {
            try ctx.err.print("plastiq: cannot use '{s}': {s}\n", .{ sp, @errorName(e) });
            return 1;
        };
        made += 1;
    }

    var stack = try cmd_play.MixStack.create(ctx, svc, store, 1.0);
    defer stack.destroy();
    const mgr = stack.mgr;
    const sa = core.player.Player.songOf(items[0]);
    const sc = core.player.Player.songOf(items[1]);
    mgr.request(sa, sc);
    var waited: usize = 0;
    while (true) {
        const st = mgr.status(sa.id, sc.id) orelse .failed;
        if (st != .pending) break;
        waited += 1;
        if (waited % 100 == 0) try ctx.err.print("waiting for the mix ({d}s)...\n", .{waited / 10});
        try ctx.io.sleep(.fromMilliseconds(100), .awake);
    }
    const t = mgr.lookup(sa.id, sc.id) orelse {
        const lines = try svc.log.tail(gpa, 3);
        defer {
            for (lines) |l| gpa.free(l);
            gpa.free(lines);
        }
        try ctx.err.writeAll("plastiq: the mix failed\n");
        for (lines) |l| try ctx.err.print("{s}\n", .{l});
        return 1;
    };

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try core.mix_transition.toJson(t.*, &aw.writer);
    try ctx.out.print("{s}\n", .{aw.written()});
    try ctx.out.flush();

    if (!preview and out_path == null) return 0;

    const be = stack.backend.backend();
    const src_a = be.source(be.ctx, sa) catch |e| {
        try ctx.err.print("plastiq: cannot read '{s}': {s}\n", .{ sa.title, @errorName(e) });
        return 1;
    };
    const src_c = be.source(be.ctx, sc) catch |e| {
        try ctx.err.print("plastiq: cannot read '{s}': {s}\n", .{ sc.title, @errorName(e) });
        return 1;
    };
    const clip_src = try store.acquire("preview_clip", t.clip_path);
    try waitDone(ctx.io, clip_src);

    var samples: std.ArrayList(i16) = .empty;
    defer samples.deinit(gpa);
    const a_start = t.aStartFrames();
    const from_a = a_start -| (preview_seconds * core.pcm.rate);
    try readRange(gpa, src_a, from_a, a_start, &samples);
    try readRange(gpa, clip_src, 0, clip_src.totalFrames() orelse 0, &samples);
    const c_resume = t.cResumeFrames();
    try readRange(gpa, src_c, c_resume, c_resume + preview_seconds * core.pcm.rate, &samples);

    const tmp_path = try std.fs.path.join(gpa, &.{ ctx.dirs.cache, "mixes", "preview.wav" });
    defer gpa.free(tmp_path);
    const wav_path = out_path orelse tmp_path;
    if (std.fs.path.dirname(wav_path)) |d| try std.Io.Dir.cwd().createDirPath(ctx.io, d);
    try core.pcm.writeWavFile(ctx.io, wav_path, samples.items);
    if (out_path) |p| try ctx.err.print("wrote {s}\n", .{p});
    if (!preview) return 0;

    var rnd: [4]u8 = undefined;
    ctx.io.random(&rnd);
    var idb: [32]u8 = undefined;
    const pid = try std.fmt.bufPrint(&idb, "preview_{x}", .{rnd});
    const play_src = try store.acquire(pid, wav_path);
    try waitDone(ctx.io, play_src);

    const engine = try core.engine.Engine.init(gpa, ctx.io);
    defer engine.deinit();
    const use_null = if (ctx.env.get("PLASTIQ_AUDIO")) |v| std.mem.eql(u8, v, "null") else false;
    engine.openDevice(use_null) catch |e| {
        try ctx.err.print("plastiq: cannot open audio device: {s}\n", .{@errorName(e)});
        return 1;
    };
    try engine.startThread();
    try engine.playFrom(&.{.{ .source = play_src, .tag = 1 }}, true);
    var tty = term_mod.Term.enter() catch null;
    defer if (tty) |*tt| tt.leave();
    while (true) {
        const snap = engine.snapshot();
        if (snap.ended) break;
        if (tty) |*tt| {
            if (tt.readKey(50)) |k| switch (k) {
                .quit => break,
                .char => |ch| if (ch == 'q') break,
                else => {},
            };
        } else try ctx.io.sleep(.fromMilliseconds(50), .awake);
    }
    engine.stop();
    return 0;
}
