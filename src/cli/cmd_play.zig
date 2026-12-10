const std = @import("std");
const core = @import("plastiq_core");
const main = @import("main.zig");
const term_mod = @import("term.zig");
const services = @import("services.zig");
const cmd_library = @import("cmd_library.zig");

const audio_exts = [_][]const u8{ ".wav", ".mp3", ".flac", ".ogg", ".oga", ".opus", ".m4a", ".aac", ".wma", ".aif", ".aiff" };

pub const Options = struct {
    mix: bool = false,
    mix_chance: ?f64 = null,
    shuffle: bool = false,
    repeat: core.player.Repeat = .off,
    items: []const []const u8 = &.{},
    filter: cmd_library.Filter = .{},
    output: ?[]const u8 = null,
};

pub fn parseOptions(gpa: std.mem.Allocator, args: []const []const u8) !Options {
    var o = Options{};
    var items: std.ArrayList([]const u8) = .empty;
    errdefer items.deinit(gpa);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (try o.filter.take(gpa, args, &i)) continue;
        if (std.mem.eql(u8, a, "--mix")) {
            o.mix = true;
        } else if (std.mem.eql(u8, a, "-o")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            o.output = args[i];
        } else if (std.mem.eql(u8, a, "--shuffle")) {
            o.shuffle = true;
        } else if (std.mem.eql(u8, a, "--mix-chance")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            const v = std.fmt.parseFloat(f64, args[i]) catch return error.InvalidValue;
            if (!(v >= 0 and v <= 1)) return error.InvalidValue;
            o.mix_chance = v;
        } else if (std.mem.eql(u8, a, "--repeat")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            o.repeat = std.meta.stringToEnum(core.player.Repeat, args[i]) orelse return error.InvalidValue;
        } else if (std.mem.startsWith(u8, a, "--")) {
            return error.UnknownFlag;
        } else try items.append(gpa, a);
    }
    o.items = try items.toOwnedSlice(gpa);
    return o;
}

fn isAudio(name: []const u8) bool {
    const ext = std.fs.path.extension(name);
    for (audio_exts) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

pub fn expandItems(gpa: std.mem.Allocator, io: std.Io, specs: []const []const u8, out: *std.ArrayList([]u8)) !void {
    for (specs) |spec| {
        const cwd = std.Io.Dir.cwd();
        const st = cwd.statFile(io, spec, .{}) catch return error.ItemNotFound;
        if (st.kind == .directory) {
            var dir = try cwd.openDir(io, spec, .{ .iterate = true });
            defer dir.close(io);
            var walker = try dir.walk(gpa);
            defer walker.deinit();
            var found: std.ArrayList([]u8) = .empty;
            defer found.deinit(gpa);
            errdefer for (found.items) |f| gpa.free(f);
            while (try walker.next(io)) |e| {
                if (e.kind != .file or !isAudio(e.basename)) continue;
                try found.append(gpa, try std.fs.path.join(gpa, &.{ spec, e.path }));
            }
            std.mem.sort([]u8, found.items, {}, struct {
                fn lt(_: void, a: []u8, b: []u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.lt);
            try out.appendSlice(gpa, found.items);
        } else {
            try out.append(gpa, try gpa.dupe(u8, spec));
        }
    }
}

fn clock(buf: []u8, frames: u64) []const u8 {
    const s = frames / core.pcm.rate;
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ s / 60, s % 60 }) catch "";
}

fn drawStatus(ctx: *main.Ctx, p: *core.player.Player, flash: []const u8) !void {
    const st = p.state();
    const cur = p.current() orelse return;
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    const pos = clock(&b1, st.position);
    const dur = if (st.duration) |d| clock(&b2, d) else "--:--";
    const icon: []const u8 = if (st.finished) "■" else if (!st.playing) "⏸" else if (st.buffering) "…" else "▶";
    const next_title = if (p.nextItem()) |n| n.title else "none";
    var nb: [160]u8 = undefined;
    var ib: [96]u8 = undefined;
    var mb: [32]u8 = undefined;
    const mixword: []const u8 = if (p.mix_on) (std.fmt.bufPrint(&mb, "on {d}%", .{@as(i64, @intFromFloat(@round((if (p.chance) |c| c.value else 0) * 100)))}) catch "on") else "off";
    try ctx.out.print("\r\x1b[K{s} {d}/{d} {s}{s} {s}/{s}{s} | next: {s} | shuffle {s} repeat {s} mix {s}{s}{s}", .{
        icon,
        st.index + 1,
        st.count,
        cur.title,
        infoNote(&ib, p),
        pos,
        dur,
        if (p.playing_clip) " (mixing)" else "",
        next_title,
        if (st.shuffle) "on" else "off",
        @tagName(st.repeat),
        mixword,
        changeNote(&nb, p),
        if (flash.len > 0) " | " else "",
    });
    try ctx.out.writeAll(flash);
    try ctx.out.flush();
}

pub const MixStack = struct {
    gpa: std.mem.Allocator,
    client: core.mix_client.MixClient,
    backend: core.mix_backend.Real,
    mgr: *core.transition_manager.Manager,
    chance: core.mix_chance.MixChance,
    mixes_dir: []u8,
    infos_path: []u8,

    pub fn create(ctx: *main.Ctx, svc: *services.Services, store: *core.pcm_store.Store, chance_value: f64) !*MixStack {
        const gpa = ctx.gpa;
        const self = try gpa.create(MixStack);
        errdefer gpa.destroy(self);
        self.gpa = gpa;
        self.client = .{ .gpa = gpa, .io = ctx.io, .http = svc.http, .base = svc.loaded.effective.datanest_base, .log = &svc.log };
        const cloud: ?*core.cloud_store.CloudStore = svc.cloud;
        self.backend = core.mix_backend.Real.init(gpa, ctx.io, store, cloud, &self.client, &svc.session);
        errdefer self.backend.deinit();
        self.mixes_dir = try std.fs.path.join(gpa, &.{ ctx.dirs.cache, "mixes" });
        errdefer gpa.free(self.mixes_dir);
        self.infos_path = try std.fs.path.join(gpa, &.{ ctx.dirs.state, "infos.json" });
        errdefer gpa.free(self.infos_path);
        self.mgr = try core.transition_manager.Manager.init(gpa, ctx.io, self.backend.backend(), self.mixes_dir, self.infos_path, &svc.log, true);
        errdefer self.mgr.deinit();
        var seed: [8]u8 = undefined;
        ctx.io.random(&seed);
        self.chance = core.mix_chance.MixChance.init(gpa, std.mem.readInt(u64, &seed, .little));
        self.chance.value = chance_value;
        self.chance.log = &svc.log;
        return self;
    }

    pub fn busy(self: *MixStack) bool {
        return self.mgr.pendingCount() > 0;
    }

    pub fn destroy(self: *MixStack) void {
        self.mgr.deinit();
        self.chance.deinit();
        self.backend.deinit();
        self.gpa.free(self.mixes_dir);
        self.gpa.free(self.infos_path);
        self.gpa.destroy(self);
    }
};

fn changeNote(buf: []u8, p: *core.player.Player) []const u8 {
    const nc = p.nextChange() orelse return "";
    const st = nc.status orelse return " | mix: none";
    return switch (st) {
        .pending => " | mix: pending",
        .failed => " | mix: failed",
        .ready => std.fmt.bufPrint(buf, " | mix: ready{s}{s}{s}", .{
            if (nc.strategy != null) " " else "",
            nc.strategy orelse "",
            if (nc.has_decision) (if (nc.by_ai) " (AI)" else " (rules)") else "",
        }) catch "",
    };
}

fn infoNote(buf: []u8, p: *core.player.Player) []const u8 {
    const m = p.mixer orelse return "";
    const cur = p.current() orelse return "";
    const i = m.infoOf(cur.id) orelse return "";
    return std.fmt.bufPrint(buf, " [{s} {d} bpm {s}]", .{ i.camelot, @as(i64, @intFromFloat(@round(i.bpm))), i.genre }) catch "";
}

pub fn buildItems(ctx: *main.Ctx, opts: Options, out: *std.ArrayList(*core.player.Item), svc_out: *?*services.Services) !u8 {
    const gpa = ctx.gpa;
    var listing: ?core.cloud_api.Listing = null;
    defer if (listing) |*l| l.deinit();
    for (opts.items) |spec| {
        if (!std.mem.startsWith(u8, spec, "mixpla:")) {
            var paths: std.ArrayList([]u8) = .empty;
            defer {
                for (paths.items) |x| gpa.free(x);
                paths.deinit(gpa);
            }
            try expandItems(gpa, ctx.io, &.{spec}, &paths);
            for (paths.items) |p| try out.append(gpa, try core.player.Player.makeItem(gpa, p));
            continue;
        }
        if (svc_out.* == null) {
            svc_out.* = try services.Services.create(ctx);
            if (!svc_out.*.?.session.signedIn()) return cmd_library.signedOut(ctx);
        }
        const svc = svc_out.*.?;
        const store = try svc.cloudStore(ctx.io);
        const what = spec["mixpla:".len..];
        if (listing == null) {
            listing = cmd_library.fetchList(ctx, svc) catch |e| return if (e == error.SignedOut) cmd_library.signedOut(ctx) else 1;
        }
        if (std.mem.eql(u8, what, "all")) {
            const f = opts.filter.view();
            for (listing.?.songs) |s| {
                if (!f.matches(s.info)) continue;
                try out.append(gpa, try core.player.Player.makeCloudItem(gpa, store, s.slug, s.title, s.artist));
            }
        } else {
            var title: []const u8 = what;
            var artist: []const u8 = "";
            for (listing.?.songs) |s| if (std.mem.eql(u8, s.slug, what)) {
                title = s.title;
                artist = s.artist;
            };
            try out.append(gpa, try core.player.Player.makeCloudItem(gpa, store, what, title, artist));
        }
    }
    return 0;
}

pub fn run(ctx: *main.Ctx, args: []const []const u8) !u8 {
    const gpa = ctx.gpa;
    var opts = parseOptions(gpa, args) catch |e| {
        try ctx.err.print("plastiq: bad play arguments: {s}\n", .{@errorName(e)});
        return 2;
    };
    defer gpa.free(opts.items);
    if (opts.items.len == 0) {
        try ctx.err.writeAll("usage: plastiq play <items>... [--mix] [--mix-chance 0.7] [--shuffle] [--repeat off|all|one]\n");
        return 2;
    }

    defer opts.filter.deinit(gpa);

    const cfg_path = try ctx.dirs.configFile(gpa);
    defer gpa.free(cfg_path);
    var loaded = try core.config.load(gpa, ctx.io, cfg_path, ctx.env);
    defer loaded.deinit();

    var svc: ?*services.Services = null;
    defer if (svc) |sv| sv.destroy();

    const store = try core.pcm_store.Store.init(gpa, ctx.io, ctx.dirs.cache, loaded.effective.pcm_cache_limit);
    defer store.deinit();
    const engine = try core.engine.Engine.init(gpa, ctx.io);
    defer engine.deinit();
    const use_null = if (ctx.env.get("PLASTIQ_AUDIO")) |v| std.mem.eql(u8, v, "null") else false;
    engine.openDevice(use_null) catch |e| {
        try ctx.err.print("plastiq: cannot open audio device: {s}\n", .{@errorName(e)});
        return 1;
    };
    try engine.startThread();

    var player = core.player.Player.init(gpa, ctx.io, store, engine);
    defer player.deinit();
    player.shuffle = false;
    player.repeat = opts.repeat;
    var stack: ?*MixStack = null;
    defer if (stack) |st| st.destroy();
    const chance_value = opts.mix_chance orelse loaded.effective.mix_chance;

    if (opts.mix and svc == null) {
        svc = try services.Services.create(ctx);
        if (!svc.?.session.signedIn()) return cmd_library.signedOut(ctx);
    }

    var item_list: std.ArrayList(*core.player.Item) = .empty;
    defer item_list.deinit(gpa);
    const built = buildItems(ctx, opts, &item_list, &svc) catch |e| {
        for (item_list.items) |it| player.freeItemPublic(it);
        try ctx.err.print("plastiq: cannot read items: {s}\n", .{@errorName(e)});
        return 1;
    };
    if (built != 0) {
        for (item_list.items) |it| player.freeItemPublic(it);
        return built;
    }
    if (item_list.items.len == 0) {
        try ctx.err.writeAll("plastiq: nothing to play\n");
        return 1;
    }
    if (svc) |sv| player.log = &sv.log;
    player.shuffle = opts.shuffle;
    if (opts.mix) {
        stack = try MixStack.create(ctx, svc.?, store, chance_value);
        player.mixer = stack.?.mgr;
        player.chance = &stack.?.chance;
        player.mix_on = true;
    }
    try player.setQueue(item_list.items, 0, true);

    var tty = term_mod.Term.enter() catch null;
    defer if (tty) |*t| t.leave();

    var events: std.ArrayList(core.player.Event) = .empty;
    defer events.deinit(gpa);
    var flash_buf: [160]u8 = undefined;
    var flash: []const u8 = "";
    var quit = false;
    var idle_after_finish: usize = 0;
    while (!quit) {
        try player.tick();
        events.clearRetainingCapacity();
        try player.takeEvents(&events);
        for (events.items) |e| switch (e) {
            .load_failed => |i| flash = std.fmt.bufPrint(&flash_buf, "cannot load {s}", .{player.queue.items[i].title}) catch "",
            else => {},
        };
        try drawStatus(ctx, &player, flash);
        if (player.state().finished) {
            idle_after_finish += 1;
            if (idle_after_finish > 2) break;
        }
        if (tty) |*t| {
            if (t.readKey(50)) |k| {
                flash = "";
                switch (k) {
                    .quit => quit = true,
                    .right => try player.seekBy(true),
                    .left => try player.seekBy(false),
                    .char => |ch| switch (ch) {
                        ' ' => player.togglePause(),
                        'n' => try player.next(),
                        'p' => try player.previous(),
                        's' => player.setShuffle(!player.shuffle),
                        'r' => player.cycleRepeat(),
                        'm' => {
                            if (stack == null) {
                                if (svc == null) svc = try services.Services.create(ctx);
                                if (!svc.?.session.signedIn()) {
                                    flash = "sign in to mix (plastiq login)";
                                } else {
                                    player.log = &svc.?.log;
                                    stack = try MixStack.create(ctx, svc.?, store, chance_value);
                                    player.mixer = stack.?.mgr;
                                    player.chance = &stack.?.chance;
                                }
                            }
                            if (stack != null) player.setMixing(!player.mix_on);
                        },
                        '+', '=' => if (player.chance) |c| {
                            c.value = @min(1.0, @round((c.value + 0.1) * 10) / 10);
                            player.dirty = true;
                        },
                        '-' => if (player.chance) |c| {
                            c.value = @max(0.0, @round((c.value - 0.1) * 10) / 10);
                            player.dirty = true;
                        },
                        'l' => if (svc) |sv| {
                            const lines = try sv.log.tail(gpa, 5);
                            defer {
                                for (lines) |l| gpa.free(l);
                                gpa.free(lines);
                            }
                            try ctx.out.writeAll("\r\x1b[K\n");
                            for (lines) |l| try ctx.out.print("\r\x1b[K{s}\n", .{l});
                        },
                        'q' => quit = true,
                        else => {},
                    },
                    else => {},
                }
            }
        } else {
            try ctx.io.sleep(.fromMilliseconds(50), .awake);
        }
    }
    player.stop();
    try ctx.out.writeAll("\n");
    if (stack) |st| if (st.busy()) {
        try ctx.out.flush();
        if (tty) |*t| t.leave();
        std.process.exit(0);
    };
    return 0;
}

test "options" {
    const gpa = std.testing.allocator;
    const o = try parseOptions(gpa, &.{ "a.mp3", "--shuffle", "--repeat", "all", "--mix-chance", "0.5", "dir" });
    defer gpa.free(o.items);
    try std.testing.expect(o.shuffle);
    try std.testing.expectEqual(core.player.Repeat.all, o.repeat);
    try std.testing.expectEqual(@as(?f64, 0.5), o.mix_chance);
    try std.testing.expectEqual(@as(usize, 2), o.items.len);
    try std.testing.expectError(error.UnknownFlag, parseOptions(gpa, &.{"--nope"}));
    try std.testing.expectError(error.InvalidValue, parseOptions(gpa, &.{ "--repeat", "x" }));
}

test "folders expand recursively, sorted" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var out: std.ArrayList([]u8) = .empty;
    defer {
        for (out.items) |x| gpa.free(x);
        out.deinit(gpa);
    }
    try expandItems(gpa, io, &.{"test/fixtures"}, &out);
    try std.testing.expect(out.items.len >= 6);
    try std.testing.expect(std.mem.lessThan(u8, out.items[0], out.items[1]));
}
