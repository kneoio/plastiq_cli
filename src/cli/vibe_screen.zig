//! The Vibe screen: tell the DJ a wish, start the vibe, and hear it.
const std = @import("std");
const builtin = @import("builtin");
const vaxis = @import("vaxis");
const core = @import("plastiq_core");
const main = @import("main.zig");
const services = @import("services.zig");
const saved_state = @import("saved_state.zig");
const Gps = @import("gps.zig").Gps;
const spin_frames = @import("cmd_play.zig").spin_frames;
const cmd_play = @import("cmd_play.zig");
const pillColors = cmd_play.pillColors;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const TextInput = vaxis.widgets.TextInput;
const Vibe = core.saved_vibes.Vibe;
const tl_mod = core.party_timeline;

const Event = union(enum) {
    key_press: vaxis.Key,
    winsize: vaxis.Winsize,
    paste: []const u8,
};

const tick_ms = 50;
/// Ticks between playlist reads.
const playlist_ticks = 60;
/// Ticks between asking the server whether a held vibe still lives.
const alive_ticks = 600;

const licence_note = "Playing in a public place? You may need a music licence.";

const bold: vaxis.Style = .{ .bold = true };
const dim: vaxis.Style = .{ .dim = true };
const marked: vaxis.Style = .{ .reverse = true };

/// Server text must not drive the terminal: control characters become spaces.
pub fn clean(arena: Allocator, text: []const u8) ![]const u8 {
    const view = std.unicode.Utf8View.init(text) catch return "?";
    var it = view.iterator();
    var out: std.ArrayList(u8) = .empty;
    while (it.nextCodepointSlice()) |cp| {
        const n = std.unicode.utf8Decode(cp) catch continue;
        if (n == '\n') {
            try out.append(arena, '\n');
        } else if (n < 0x20 or (n >= 0x7f and n < 0xa0)) {
            try out.append(arena, ' ');
        } else try out.appendSlice(arena, cp);
    }
    return out.items;
}

test "clean drops escape sequences and keeps lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("a [2J\nb é", try clean(arena.allocator(), "a\x1b[2J\nb é"));
}

/// A quick refusal comes with a code and no reason.
fn rejection(category: ?[]const u8) []const u8 {
    const code = category orelse return "";
    const texts = [_][2][]const u8{
        .{ "not_event", "It does not read as a wish for music or an event." },
        .{ "garbled", "It could not be understood." },
        .{ "abusive", "It reads as abusive." },
        .{ "illegal", "It asks for something that is not allowed." },
        .{ "spam", "It reads as an ad." },
        .{ "jailbreak", "It reads as an instruction to the system." },
    };
    for (texts) |t| if (std.mem.eql(u8, code, t[0])) return t[1];
    return "";
}

fn mmss(arena: Allocator, ms: i64) ![]const u8 {
    const total: u64 = @intCast(@divTrunc(@max(ms, 0), 1000));
    return std.fmt.allocPrint(arena, "{d}:{d:0>2}", .{ total / 60, total % 60 });
}

fn strings(arena: Allocator, object: std.json.Value, key: []const u8) ![]const u8 {
    if (object != .object) return "";
    const v = object.object.get(key) orelse return "";
    if (v != .array) return "";
    var out: std.ArrayList(u8) = .empty;
    for (v.array.items) |item| {
        if (item != .string) continue;
        if (out.items.len > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, item.string);
    }
    return out.items;
}

/// The wished or scripted music, one line per fact. The server sends none
/// when no scene of the event asks for a genre or label.
fn musicLines(arena: Allocator, music_: ?std.json.Value, out: *std.ArrayList([]const u8)) !void {
    const music = music_ orelse std.json.Value.null;
    if (music != .object) return out.append(arena, "Music (from the event): not limited to any genre or label");
    try out.append(arena, if (core.party.fromWish(music)) "Music (from your wish)" else "Music (from the event)");
    const genres = try strings(arena, music, "genreNames");
    const labels = try strings(arena, music, "labelNames");
    if (genres.len + labels.len > 0) {
        try out.append(arena, try std.fmt.allocPrint(arena, "  {s}{s}{s}", .{ genres, if (genres.len > 0 and labels.len > 0) ", " else "", labels }));
    }
    for ([_][2][]const u8{ .{ "minBpm", "From" }, .{ "maxBpm", "Up to" } }) |b| {
        if (music.object.get(b[0])) |v| if (v == .integer) {
            try out.append(arena, try std.fmt.allocPrint(arena, "  {s} {d} BPM", .{ b[1], v.integer }));
        };
    }
    const avoid = try strings(arena, music, "avoidMoods");
    if (avoid.len > 0) try out.append(arena, try std.fmt.allocPrint(arena, "  Left out: {s}", .{avoid}));
    const scenes = music.object.get("scenes") orelse return;
    if (scenes != .array) return;
    for (scenes.array.items) |scene| {
        if (scene != .object) continue;
        const title = scene.object.get("title") orelse continue;
        if (title != .string) continue;
        const of_genres = try strings(arena, scene, "genres");
        const of_labels = try strings(arena, scene, "labels");
        try out.append(arena, try std.fmt.allocPrint(arena, "  {s}: {s}{s}{s}", .{ title.string, of_genres, if (of_genres.len > 0 and of_labels.len > 0) ", " else "", of_labels }));
    }
}

/// What was decided for a vibe, as the app lists it; one entry per line.
fn decisionLines(arena: Allocator, running: core.saved_vibes.Running) ![]const []const u8 {
    const vibe = running.vibe;
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(arena, try std.fmt.allocPrint(arena, "Your wish: {s}", .{vibe.text}));
    if (vibe.stream.len > 0) try out.append(arena, try std.fmt.allocPrint(arena, "Vibe detected: {s}", .{vibe.stream}));
    var buf: [64]u8 = undefined;
    var it = vibe.variables.map.iterator();
    while (it.next()) |v| try out.append(arena, try std.fmt.allocPrint(arena, "  {s}: {s}", .{ core.party.readableName(&buf, v.key_ptr.*), v.value_ptr.* }));
    try musicLines(arena, vibe.music, &out);
    const wished = if (vibe.music) |m| core.party.fromWish(m) else false;
    if (running.saved and !wished) try out.append(arena, "  As of when the DJ accepted the wish.");
    if (running.fit) |f| {
        const total = f.matched + f.fitting + f.unanalysed + f.clashing;
        if (f.matched < total) try out.append(arena, try std.fmt.allocPrint(arena, "Songs matching your music: {d} of {d}", .{ f.matched, total }));
        if (f.unanalysed > 0) try out.append(arena, try std.fmt.allocPrint(arena, "Songs not analysed yet, which may not fit: {d}", .{f.unanalysed}));
        if (f.clashing > 0) try out.append(arena, try std.fmt.allocPrint(arena, "Songs that don't fit the mood or tempo: {d}", .{f.clashing}));
    }
    return out.items;
}

test "the decision lists the event's scenes, or says that nothing limits the music" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const music = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"source":"script","scenes":[{"title":"Road","genres":["pop","rock"],"labels":["summer"]}]}
    , .{});
    var lines = try decisionLines(a, .{ .vibe = .{ .text = "viagem", .scriptSlug = "s", .djId = "d", .stream = "Traveling", .music = music }, .started_ms = 0 });
    try std.testing.expectEqual(@as(usize, 4), lines.len);
    try std.testing.expectEqualStrings("Vibe detected: Traveling", lines[1]);
    try std.testing.expectEqualStrings("  Road: pop, rock, summer", lines[3]);
    lines = try decisionLines(a, .{ .vibe = .{ .text = "viagem", .scriptSlug = "s", .djId = "d" }, .saved = true, .started_ms = 0 });
    try std.testing.expectEqualStrings("Music (from the event): not limited to any genre or label", lines[1]);
}

const buffer_cells = 8;
/// Half a second of sound for each half of a Braille cell: the bar is full at 8 s.
const buffer_step = core.pcm.rate / 2;
/// The vibe and the trip take longer, so their bars are wider.
const progress_cells = 16;

/// A Braille bar with `steps` half cells filled.
fn brailleBar(comptime cells: usize, out: *[cells * 3]u8, steps: u64) []const u8 {
    for (0..cells) |i| {
        const cp: u21 = if (steps >= i * 2 + 2) 0x28FF else if (steps == i * 2 + 1) 0x2847 else 0x28C0;
        _ = std.unicode.utf8Encode(cp, out[i * 3 ..][0..3]) catch unreachable;
    }
    return out;
}

/// The sound downloaded and not yet heard.
fn bufferBar(out: *[buffer_cells * 3]u8, frames: u64) []const u8 {
    return brailleBar(buffer_cells, out, (frames + buffer_step / 2) / buffer_step);
}

/// How much of `total` is done; full only at its end.
fn progressBar(out: *[progress_cells * 3]u8, done: f64, total: f64) []const u8 {
    const part = if (total > 0) std.math.clamp(done / total, 0, 1) else 0;
    return brailleBar(progress_cells, out, @intFromFloat(part * progress_cells * 2));
}

test "the buffer bar fills by half cells and stops at full" {
    var out: [buffer_cells * 3]u8 = undefined;
    try std.testing.expectEqualStrings("⣀⣀⣀⣀⣀⣀⣀⣀", bufferBar(&out, 0));
    try std.testing.expectEqualStrings("⣿⡇⣀⣀⣀⣀⣀⣀", bufferBar(&out, buffer_step * 3));
    try std.testing.expectEqualStrings("⣿⣿⣿⣿⣿⣿⣿⣿", bufferBar(&out, buffer_step * 40));
}

test "the progress bar is full only at the end" {
    var out: [progress_cells * 3]u8 = undefined;
    try std.testing.expectEqualStrings("⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀⣀", progressBar(&out, 0, 60));
    try std.testing.expectEqualStrings("⣿⣿⣿⣿⣿⣿⣿⣿⣀⣀⣀⣀⣀⣀⣀⣀", progressBar(&out, 30, 60));
    try std.testing.expectEqualStrings("⣿⣿⣿⣿⣿⣿⣿⣿⣿⣿⣿⣿⣿⣿⣿⡇", progressBar(&out, 59.9, 60));
    try std.testing.expectEqualStrings("⣿⣿⣿⣿⣿⣿⣿⣿⣿⣿⣿⣿⣿⣿⣿⣿", progressBar(&out, 90, 60));
}

/// The party stream through ffmpeg and the sound device.
const Audio = struct {
    store: ?*core.pcm_store.Store = null,
    engine: ?*core.engine.Engine = null,
    source: ?*core.pcm_store.PcmSource = null,
    problem: []const u8 = "",
    no_ffmpeg: bool = false,
    gpa: std.mem.Allocator = undefined,
    ffmpeg: []const u8 = "",

    fn start(ctx: *main.Ctx, svc: *services.Services, url: []const u8) Audio {
        var self = Audio{};
        self.open(ctx, svc, url) catch |e| {
            self.close();
            self.no_ffmpeg = e == error.NoFfmpeg;
            self.problem = switch (e) {
                error.NoAudioDevice => "No sound: cannot open the audio device.",
                error.NoFfmpeg => if (builtin.os.tag == .windows)
                    "No sound: ffmpeg is missing, ctrl+f installs it."
                else
                    "No sound: the vibe needs ffmpeg installed.",
                else => "No sound: the audio could not be started.",
            };
        };
        return self;
    }

    fn open(self: *Audio, ctx: *main.Ctx, svc: *services.Services, url: []const u8) !void {
        var found: [std.fs.max_path_bytes]u8 = undefined;
        const ffmpeg = findFfmpeg(ctx, &found) orelse return error.NoFfmpeg;
        self.store = try core.pcm_store.Store.init(ctx.gpa, ctx.io, ctx.dirs.cache, svc.loaded.effective.pcm_cache_limit);
        self.gpa = ctx.gpa;
        self.ffmpeg = try ctx.gpa.dupe(u8, ffmpeg);
        self.store.?.ffmpeg = self.ffmpeg;
        self.engine = try core.engine.Engine.init(ctx.gpa, ctx.io);
        const use_null = if (ctx.env.get("PLASTIQ_AUDIO")) |v| std.mem.eql(u8, v, "null") else false;
        try self.engine.?.openDevice(use_null);
        try self.engine.?.startThread();
        var rnd: [6]u8 = undefined;
        ctx.io.random(&rnd);
        var id: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&id, "party-{x}", .{rnd});
        self.source = try self.store.?.acquireLive(name, url);
        try self.engine.?.playFrom(&.{.{ .source = self.source.?, .tag = 1 }}, true);
    }

    /// On PATH, or where winget puts it, which an already open terminal does not see.
    fn findFfmpeg(ctx: *main.Ctx, buf: []u8) ?[]const u8 {
        if (runs(ctx, "ffmpeg")) return "ffmpeg";
        if (builtin.os.tag != .windows) return null;
        const local = ctx.env.get("LOCALAPPDATA") orelse return null;
        const path = std.fmt.bufPrint(buf, "{s}\\Microsoft\\WinGet\\Links\\ffmpeg.exe", .{local}) catch return null;
        return if (runs(ctx, path)) path else null;
    }

    fn runs(ctx: *main.Ctx, ffmpeg: []const u8) bool {
        var child = std.process.spawn(ctx.io, .{ .argv = &.{ ffmpeg, "-version" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return false;
        const term = child.wait(ctx.io) catch return false;
        return switch (term) {
            .exited => |code| code == 0,
            else => false,
        };
    }

    /// Frames downloaded and not yet heard; null when there is no sound to fill.
    fn buffered(self: *Audio) ?u64 {
        const e = self.engine orelse return null;
        const s = self.source orelse return null;
        if (s.hasFailed()) return null;
        const heard = if (e.snapshot().audible) |a| a.frame else 0;
        return s.readyFrames() -| heard;
    }

    fn note(self: *Audio) []const u8 {
        if (self.problem.len > 0) return self.problem;
        const e = self.engine orelse return "";
        if (self.source) |s| if (s.hasFailed()) return "No sound: the stream could not be read.";
        return if (e.snapshot().buffering) "Buffering..." else "Playing";
    }

    fn install(ctx: *main.Ctx) bool {
        var child = std.process.spawn(ctx.io, .{
            .argv = &.{ "winget", "install", "--id", "Gyan.FFmpeg", "-e", "--silent", "--accept-source-agreements", "--accept-package-agreements" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch return false;
        const term = child.wait(ctx.io) catch return false;
        return switch (term) {
            .exited => |code| code == 0,
            else => false,
        };
    }

    fn close(self: *Audio) void {
        if (self.source) |s| s.cancel.store(true, .release);
        if (self.engine) |e| e.stop();
        if (self.store) |st| st.deinit();
        if (self.ffmpeg.len > 0) self.gpa.free(self.ffmpeg);
        if (self.engine) |e| e.deinit();
        self.* = .{};
    }
};

/// Reads the party playlist on its own thread, so a slow answer never holds the keys.
const Playlist = struct {
    ctx: *main.Ctx,
    svc: *services.Services,
    url: []const u8,
    mutex: Io.Mutex = .init,
    body: ?[]u8 = null,
    quit: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn run(self: *Playlist) void {
        var api = core.party.Api{ .gpa = self.ctx.gpa, .http = self.svc.http, .base = self.svc.loaded.effective.jesoos_base };
        var ticks: usize = 0;
        while (!self.quit.load(.acquire)) {
            if (ticks % playlist_ticks == 0) {
                var arena = std.heap.ArenaAllocator.init(self.ctx.gpa);
                defer arena.deinit();
                if (api.playlist(arena.allocator(), self.url)) |text| {
                    if (self.ctx.gpa.dupe(u8, text)) |copy| self.put(copy) else |_| {}
                } else |_| {}
            }
            ticks += 1;
            self.ctx.io.sleep(.fromMilliseconds(tick_ms), .awake) catch {};
        }
    }

    fn put(self: *Playlist, text: []u8) void {
        self.mutex.lockUncancelable(self.ctx.io);
        defer self.mutex.unlock(self.ctx.io);
        if (self.body) |old| self.ctx.gpa.free(old);
        self.body = text;
    }

    fn take(self: *Playlist) ?[]u8 {
        self.mutex.lockUncancelable(self.ctx.io);
        defer self.mutex.unlock(self.ctx.io);
        defer self.body = null;
        return self.body;
    }

    fn stop(self: *Playlist) void {
        self.quit.store(true, .release);
        if (self.thread) |t| t.join();
        if (self.body) |b| self.ctx.gpa.free(b);
    }
};


const Field = struct { key: []const u8, input: TextInput };

/// The volume and equalizer, saved where the player keeps them.
const Sound = struct {
    volume: u32 = 100,
    gains: [core.eq.bands]i32 = @splat(0),

    fn load(ctx: *main.Ctx) Sound {
        var self = Sound{};
        var saved = saved_state.Saved.load(ctx.gpa, ctx.io, ctx.dirs.state) catch return self;
        defer saved.deinit();
        for (&self.gains, 0..) |*g, i| g.* = std.math.clamp(saved.getInt("audio", "equalizer", i) orelse 0, -core.eq.max_db, core.eq.max_db);
        if (saved.getNum("audio", "volume")) |x| self.volume = @intFromFloat(@max(0, @min(100, x)));
        return self;
    }

    fn save(self: Sound, ctx: *main.Ctx) void {
        var saved = saved_state.Saved.load(ctx.gpa, ctx.io, ctx.dirs.state) catch return;
        defer saved.deinit();
        saved.setNum("audio", "volume", self.volume) catch return;
        saved.setInts("audio", "equalizer", &self.gains) catch return;
        saved.save() catch {};
    }

    fn apply(self: Sound, audio: *Audio) void {
        const e = audio.engine orelse return;
        e.setVolume(self.volume);
        for (self.gains, 0..) |g, i| e.eq.set(i, g);
    }

    fn step(self: *Sound, band: usize, by: i32) void {
        self.gains[band] = std.math.clamp(self.gains[band] + by, -core.eq.max_db, core.eq.max_db);
    }
};

const Screen = struct {
    ctx: *main.Ctx,
    svc: *services.Services,
    vx: *vaxis.Vaxis,
    tty: *vaxis.Tty,
    loop: *vaxis.Loop(Event),
    /// Holds the current frame's text until the next one is drawn.
    frame: std.heap.ArenaAllocator,
    vibes_path: []const u8,
    running_path: []const u8,
    /// Set when the user leaves with ctrl+c.
    quit_app: bool = false,
    /// Set when the user leaves a running vibe to choose another source.
    open_source: bool = false,

    fn api(self: *Screen) core.party.Api {
        return .{ .gpa = self.ctx.gpa, .http = self.svc.http, .base = self.svc.loaded.effective.jesoos_base };
    }

    fn token(self: *Screen, arena: Allocator) ![]u8 {
        return (try self.svc.session.accessTokenOwned(arena)) orelse error.SignedOut;
    }

    fn begin(self: *Screen) !vaxis.Window {
        _ = self.frame.reset(.retain_capacity);
        const win = self.vx.window();
        win.clear();
        win.hideCursor();
        return win;
    }

    fn end(self: *Screen) !void {
        try self.vx.render(self.tty.writer());
        try self.tty.writer().flush();
    }

    /// Prints wrapped text at `row` and returns the row after it.
    fn put(self: *Screen, win: vaxis.Window, row: u16, text: []const u8, style: vaxis.Style) !u16 {
        if (row >= win.height) return row;
        const safe = try clean(self.frame.allocator(), text);
        const r = win.print(&.{.{ .text = safe, .style = style }}, .{ .row_offset = row, .wrap = .word });
        return r.row + 1;
    }

    /// Labels in their colours from `start`, `from` cells in, wrapped to the window.
    fn pills(self: *Screen, win: vaxis.Window, start: u16, from: u16, chips: []const core.models.CloudTag) !u16 {
        var row = start;
        var col = from;
        for (chips) |chip| {
            if (row >= win.height) break;
            const text = try std.fmt.allocPrint(self.frame.allocator(), " {s} ", .{try clean(self.frame.allocator(), chip.name)});
            const width = win.gwidth(text);
            if (col > 0 and col + width > win.width) {
                row += 1;
                col = 0;
            }
            const c = pillColors(chip.color, chip.font_color);
            _ = win.print(&.{.{ .text = text, .style = .{ .bg = .{ .rgb = c.bg }, .fg = .{ .rgb = c.fg } } }}, .{ .row_offset = row, .col_offset = col, .wrap = .none });
            col +|= width + 1;
        }
        return if (col > 0) row + 1 else row;
    }

    /// A labelled input line; the focused one shows the cursor.
    fn input(self: *Screen, win: vaxis.Window, row: u16, label: []const u8, in: *TextInput, focused: bool) !u16 {
        if (row >= win.height) return row;
        const shown = try std.fmt.allocPrint(self.frame.allocator(), "{s}{s}: ", .{ if (focused) "> " else "  ", try clean(self.frame.allocator(), label) });
        const r = win.print(&.{.{ .text = shown, .style = if (focused) bold else .{} }}, .{ .row_offset = row, .wrap = .none });
        if (r.col >= win.width) return row + 1;
        const box = win.child(.{ .x_off = @intCast(r.col), .y_off = @intCast(row), .height = 1 });
        if (focused) {
            in.draw(box);
        } else {
            const text = try std.mem.concat(self.frame.allocator(), u8, &.{ in.buf.firstHalf(), in.buf.secondHalf() });
            _ = box.print(&.{.{ .text = text }}, .{ .wrap = .none });
        }
        return row + 1;
    }

    fn typeKey(in: *TextInput, key: vaxis.Key) !void {
        try in.update(.{ .key_press = key });
    }

    fn typePaste(self: *Screen, in: *TextInput, text: []const u8) !void {
        defer self.ctx.gpa.free(text);
        const flat = try self.ctx.gpa.dupe(u8, text);
        defer self.ctx.gpa.free(flat);
        for (flat) |*c| if (c.* < 0x20) {
            c.* = ' ';
        };
        if (std.unicode.utf8ValidateSlice(flat)) try in.insertSliceAtCursor(flat);
    }

    fn contents(arena: Allocator, in: *const TextInput) ![]const u8 {
        const all = try std.mem.concat(arena, u8, &.{ in.buf.firstHalf(), in.buf.secondHalf() });
        return std.mem.trim(u8, all, " \t");
    }

    fn resize(self: *Screen, ws: vaxis.Winsize) !void {
        try self.vx.resize(self.ctx.gpa, self.tty.writer(), ws);
    }

    /// Shows a message until a key is pressed.
    fn message(self: *Screen, lines: []const []const u8) !void {
        while (true) {
            const win = try self.begin();
            var row = try self.put(win, 0, "Vibe", bold) + 1;
            for (lines) |l| row = try self.put(win, row, l, .{});
            _ = try self.put(win, row + 1, "press enter to go back, q quit", dim);
            try self.end();
            switch (try self.loop.nextEvent()) {
                .key_press => |k| {
                    if (k.matches('c', .{ .ctrl = true }) or k.matches('q', .{})) self.quit_app = true;
                    if (self.quit_app or k.matches(vaxis.Key.enter, .{}) or k.matches(vaxis.Key.escape, .{})) return;
                },
                .winsize => |ws| try self.resize(ws),
                .paste => |t| self.ctx.gpa.free(t),
            }
        }
    }

    fn waiting(self: *Screen, text: []const u8, frame: usize) !void {
        const win = try self.begin();
        const row = try self.put(win, 0, "Vibe", bold) + 1;
        const line = try std.fmt.allocPrint(self.frame.allocator(), "{s} {s}", .{ spin_frames[frame % spin_frames.len], text });
        _ = try self.put(win, row, line, .{});
        try self.end();
    }

    /// Animates `text` while the caller waits for something slow. The caller
    /// draws nothing until `stop`.
    const Spin = struct {
        screen: *Screen,
        text: []const u8,
        done: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,

        fn run(self: *Spin) void {
            var frame: usize = 0;
            while (!self.done.load(.acquire)) : (frame += 1) {
                self.screen.waiting(self.text, frame) catch {};
                self.screen.ctx.io.sleep(.fromMilliseconds(80), .awake) catch {};
            }
        }

        fn start(self: *Spin) !void {
            self.thread = try std.Thread.spawn(.{}, Spin.run, .{self});
        }

        fn stop(self: *Spin) void {
            self.done.store(true, .release);
            if (self.thread) |t| t.join();
            self.thread = null;
        }
    };

    /// Keys pressed during a wait must not act a second time.
    fn dropKeys(self: *Screen) !void {
        while (try self.loop.tryEvent()) |e| switch (e) {
            .winsize => |ws| try self.resize(ws),
            .paste => |t| self.ctx.gpa.free(t),
            .key_press => {},
        };
    }

    fn problem(self: *Screen, arena: Allocator, a: *const core.party.Api, err: anyerror) !void {
        const text = if (err == error.SignedOut or a.status == 401)
            "Sign in again (run `plastiq login`)."
        else if (err == error.TooLong or a.status == 413)
            "The wish is too long."
        else if (a.status == 400 or a.status == 409)
            try std.fmt.allocPrint(arena, "The server refused ({d}): {s}", .{ a.status, a.error_text })
        else if (a.status >= 300)
            try std.fmt.allocPrint(arena, "Something went wrong ({d}), try again.", .{a.status})
        else
            "Something went wrong, try again.";
        try self.message(&.{text});
    }

    fn callName(self: *Screen, arena: Allocator) ![]const u8 {
        var saved = try saved_state.Saved.load(self.ctx.gpa, self.ctx.io, self.ctx.dirs.state);
        defer saved.deinit();
        return arena.dupe(u8, saved.getStr("vibe", "call_name") orelse "");
    }

    fn saveCallName(self: *Screen, name: []const u8) !void {
        var saved = try saved_state.Saved.load(self.ctx.gpa, self.ctx.io, self.ctx.dirs.state);
        defer saved.deinit();
        try saved.setStr("vibe", "call_name", name);
        try saved.save();
    }

    /// The wish, the DJ's call name and the saved vibes.
    fn compose(self: *Screen) !void {
        const gpa = self.ctx.gpa;
        var wish = TextInput.init(gpa);
        defer wish.deinit();
        var name = TextInput.init(gpa);
        defer name.deinit();
        var keep = std.heap.ArenaAllocator.init(gpa);
        defer keep.deinit();
        try name.insertSliceAtCursor(try self.callName(keep.allocator()));

        var running = self.isAlive(keep.allocator());
        // Rows: the running vibe when there is one, the wish, the name, the saved vibes.
        var focus: usize = 0;
        while (!self.quit_app and !self.open_source) {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const vibes = core.saved_vibes.load(arena, self.ctx.io, self.vibes_path) catch &[_]Vibe{};
            const first: usize = @intFromBool(running);
            const count = first + 2 + vibes.len;
            focus = @min(focus, count - 1);

            const win = try self.begin();
            var row = try self.put(win, 0, "Vibe", bold) + 1;
            if (running) row = try self.put(win, row, if (focus == 0) "> Your vibe is on: go back to it" else "  Your vibe is on: go back to it", if (focus == 0) marked else .{}) + 1;
            row = try self.put(win, row, "Describe your vibe: the mood, the music, the moments...", dim);
            row = try self.input(win, row, "Wish", &wish, focus == first);
            row = try self.input(win, row, "DJ calls you", &name, focus == first + 1);
            if (vibes.len > 0) {
                row = try self.put(win, row + 1, "Saved vibes", dim);
                // Keep the focused one in sight.
                const room: usize = @max(@as(usize, win.height -| row -| 2), 1);
                const at = focus -| (first + 2);
                var i: usize = at -| (room - 1);
                while (i < vibes.len and row + 2 < win.height) : (i += 1) {
                    const on = focus == first + 2 + i;
                    const line = try std.fmt.allocPrint(self.frame.allocator(), "{s}{s}", .{ if (on) "> " else "  ", try clean(self.frame.allocator(), vibes[i].text) });
                    _ = win.print(&.{.{ .text = line, .style = if (on) marked else .{} }}, .{ .row_offset = row, .wrap = .none });
                    row += 1;
                }
            }
            _ = try self.put(win, win.height -| 1, if (focus == first or focus == first + 1) "enter choose, up/down move, ctrl+d delete saved, esc back" else "enter choose, up/down move, ctrl+d delete saved, esc back, q quit", dim);
            try self.end();

            switch (try self.loop.nextEvent()) {
                .winsize => |ws| try self.resize(ws),
                .paste => |t| if (focus == first) try self.typePaste(&wish, t) else if (focus == first + 1) try self.typePaste(&name, t) else gpa.free(t),
                .key_press => |k| {
                    const typing_here = focus == first or focus == first + 1;
                    if (k.matches('c', .{ .ctrl = true }) or (!typing_here and k.matches('q', .{}))) {
                        self.quit_app = true;
                    } else if (k.matches(vaxis.Key.escape, .{})) {
                        try self.saveCallName(try contents(arena, &name));
                        return;
                    } else if (k.matches(vaxis.Key.up, .{})) {
                        focus -|= 1;
                    } else if (k.matches(vaxis.Key.down, .{}) or k.matches(vaxis.Key.tab, .{})) {
                        focus = @min(focus + 1, count - 1);
                    } else if (k.matches(vaxis.Key.enter, .{})) {
                        try self.saveCallName(try contents(arena, &name));
                        if (running and focus == 0) {
                            try self.rejoin(arena);
                        } else if (focus == first) {
                            const text = try contents(arena, &wish);
                            if (text.len > 0) try self.ask(arena, text);
                        } else if (focus == first + 1) {
                            focus = first;
                        } else {
                            const v = vibes[focus - first - 2];
                            try self.startVibe(arena, v, true);
                        }
                        if (!self.quit_app and !self.open_source) running = self.isAlive(arena);
                    } else if (focus >= first + 2 and k.matches('d', .{ .ctrl = true })) {
                        try core.saved_vibes.remove(arena, self.ctx.io, self.vibes_path, focus - first - 2);
                    } else if (focus == first) {
                        try typeKey(&wish, k);
                    } else if (focus == first + 1) {
                        try typeKey(&name, k);
                    }
                },
            }
        }
    }

    fn isAlive(self: *Screen, arena: Allocator) bool {
        var a = self.api();
        var spin = Spin{ .screen = self, .text = "Checking for a running vibe..." };
        spin.start() catch return false;
        defer spin.stop();
        const t = self.token(arena) catch return false;
        return a.alive(arena, t) catch false;
    }

    fn rejoin(self: *Screen, arena: Allocator) !void {
        var a = self.api();
        var spin = Spin{ .screen = self, .text = "Going back to your vibe..." };
        defer spin.stop();
        try spin.start();
        const answer = if (self.token(arena)) |t| a.play(arena, t) else |e| e;
        spin.stop();
        const playing = answer catch |e| return self.problem(arena, &a, e);
        try self.dropKeys();
        const kept = core.saved_vibes.loadRunning(arena, self.ctx.io, self.running_path);
        try self.live(.{ .url = playing.streamUrl, .decision = kept });
    }

    /// Asks the DJ about the wish; an accepted one is shown to start.
    fn ask(self: *Screen, arena: Allocator, text: []const u8) !void {
        var a = self.api();
        const wish = try std.fmt.allocPrint(arena, "Your wish: {s}", .{text});
        var spin = Spin{ .screen = self, .text = try std.mem.concat(arena, u8, &.{ "Asking the DJ...\n\n", wish }) };
        defer spin.stop();
        try spin.start();
        const result = if (self.token(arena)) |t| a.assess(arena, t, text) else |e| e;
        spin.stop();
        const answer = result catch |e| return self.problem(arena, &a, e);
        try self.dropKeys();
        var lines: std.ArrayList([]const u8) = .empty;
        switch (answer.verdict) {
            .allow => {},
            .clarify => {
                try lines.append(arena, wish);
                try lines.append(arena, "The DJ needs more.");
                try lines.append(arena, answer.reason);
                for (answer.add) |s| try lines.append(arena, try std.fmt.allocPrint(arena, "Add: {s}", .{s}));
                for (answer.remove) |s| try lines.append(arena, try std.fmt.allocPrint(arena, "Take out: {s}", .{s}));
                return self.message(lines.items);
            },
            .reject => {
                try lines.append(arena, wish);
                try lines.append(arena, "The DJ did not accept the wish.");
                try lines.append(arena, if (answer.reason.len > 0) answer.reason else rejection(answer.category));
                return self.message(lines.items);
            },
        }
        const slug = answer.scriptSlug orelse return self.message(&.{"The DJ accepted the wish but named no vibe to start."});
        if (answer.djId.len == 0) return self.message(&.{"The DJ accepted the wish but did not name itself."});
        try self.review(arena, .{
            .text = text,
            .scriptSlug = slug,
            .stream = answer.stream orelse "",
            .variables = answer.details,
            .djId = answer.djId,
            .djName = answer.djName,
            .durationMinutes = answer.durationMinutes,
            .music = answer.music,
            .public = answer.public,
            .languages = answer.djLanguages,
        }, answer.reason);
    }

    /// What the DJ made of the wish, with the fields open to change.
    fn review(self: *Screen, arena: Allocator, found: Vibe, reason: []const u8) !void {
        const gpa = self.ctx.gpa;
        var fields: std.ArrayList(Field) = .empty;
        defer {
            for (fields.items) |*f| f.input.deinit();
            fields.deinit(gpa);
        }
        var it = found.variables.map.iterator();
        while (it.next()) |v| {
            var in = TextInput.init(gpa);
            errdefer in.deinit();
            try in.insertSliceAtCursor(v.value_ptr.*);
            try fields.append(gpa, .{ .key = v.key_ptr.*, .input = in });
        }
        var facts: std.ArrayList([]const u8) = .empty;
        try facts.append(arena, try std.fmt.allocPrint(arena, "Your wish: {s}", .{found.text}));
        try facts.append(arena, try std.fmt.allocPrint(arena, "Accepted by DJ {s}", .{found.djName}));
        try facts.append(arena, if (found.public) "Public" else "Personal");
        if (found.languages.len > 0) try facts.append(arena, try std.fmt.allocPrint(arena, "DJ languages: {s}", .{try std.mem.join(arena, ", ", found.languages)}));
        if (found.public) try facts.append(arena, licence_note);
        if (reason.len > 0) try facts.append(arena, reason);
        if (found.stream.len > 0) try facts.append(arena, try std.fmt.allocPrint(arena, "Vibe detected: {s}", .{found.stream}));
        if (found.durationMinutes) |m| try facts.append(arena, try std.fmt.allocPrint(arena, "Length: {d} min", .{m}));
        try musicLines(arena, found.music, &facts);

        // The fields, then the start line.
        var focus: usize = fields.items.len;
        while (!self.quit_app and !self.open_source) {
            const win = try self.begin();
            var row = try self.put(win, 0, "Vibe", bold) + 1;
            for (facts.items) |f| row = try self.put(win, row, f, .{});
            row += 1;
            var buf: [64]u8 = undefined;
            for (fields.items, 0..) |*f, i| {
                const label = try self.frame.allocator().dupe(u8, core.party.readableName(&buf, f.key));
                row = try self.input(win, row, label, &f.input, focus == i);
            }
            _ = try self.put(win, row + 1, if (focus == fields.items.len) "> Start vibe" else "  Start vibe", if (focus == fields.items.len) marked else bold);
            _ = try self.put(win, win.height -| 1, if (focus < fields.items.len) "enter next or start, up/down move, esc back" else "enter next or start, up/down move, esc back, q quit", dim);
            try self.end();

            switch (try self.loop.nextEvent()) {
                .winsize => |ws| try self.resize(ws),
                .paste => |t| if (focus < fields.items.len) try self.typePaste(&fields.items[focus].input, t) else gpa.free(t),
                .key_press => |k| {
                    if (k.matches('c', .{ .ctrl = true }) or (focus == fields.items.len and k.matches('q', .{}))) {
                        self.quit_app = true;
                    } else if (k.matches(vaxis.Key.escape, .{})) {
                        return;
                    } else if (k.matches(vaxis.Key.up, .{})) {
                        focus -|= 1;
                    } else if (k.matches(vaxis.Key.down, .{}) or k.matches(vaxis.Key.tab, .{})) {
                        focus = @min(focus + 1, fields.items.len);
                    } else if (k.matches(vaxis.Key.enter, .{})) {
                        if (focus < fields.items.len) {
                            focus += 1;
                            continue;
                        }
                        var chosen = found;
                        var variables: std.json.ArrayHashMap([]const u8) = .{};
                        for (fields.items) |*f| try variables.map.put(arena, f.key, try contents(arena, &f.input));
                        chosen.variables = variables;
                        return self.startVibe(arena, chosen, false);
                    } else if (focus < fields.items.len) {
                        try typeKey(&fields.items[focus].input, k);
                    }
                },
            }
        }
    }

    fn startVibe(self: *Screen, arena: Allocator, vibe: Vibe, saved: bool) !void {
        var a = self.api();
        var spin = Spin{ .screen = self, .text = "Starting your vibe..." };
        defer spin.stop();
        try spin.start();
        const name = try self.callName(arena);
        const result = if (self.token(arena)) |t| a.start(arena, t, .{
            .scriptSlug = vibe.scriptSlug,
            .djId = vibe.djId,
            .variables = vibe.variables,
            .durationMinutes = vibe.durationMinutes,
            .music = vibe.music,
            .userName = if (name.len > 0) name else null,
            .public = if (vibe.public) true else null,
        }) else |e| e;
        const started = result catch |e| {
            spin.stop();
            return self.problem(arena, &a, e);
        };
        try core.saved_vibes.add(arena, self.ctx.io, self.vibes_path, vibe);
        // The agenda build can take long enough for the token to run out.
        const answer = if (self.token(arena)) |t| a.play(arena, t) else |e| e;
        spin.stop();
        const playing = answer catch |e| return self.problem(arena, &a, e);
        try self.dropKeys();
        const decision = core.saved_vibes.Running{
            .vibe = vibe,
            .djName = if (started.djName.len > 0) started.djName else vibe.djName,
            .languages = started.djLanguages,
            .fit = started.music,
            .saved = saved,
            .started_ms = std.Io.Clock.real.now(self.ctx.io).toMilliseconds(),
        };
        self.keepRunning(arena, decision);
        try self.live(.{ .url = playing.streamUrl, .decision = decision });
    }

    fn keepRunning(self: *Screen, arena: Allocator, running: core.saved_vibes.Running) void {
        core.saved_vibes.saveRunning(arena, self.ctx.io, self.running_path, running) catch |e|
            self.svc.log.add("Vibe details not kept: {s}", .{@errorName(e)});
    }

    const Running = struct {
        url: []const u8,
        /// Null when this computer did not start the vibe.
        decision: ?core.saved_vibes.Running = null,
    };

    fn startAudio(self: *Screen, url: []const u8) !Audio {
        var spin = Spin{ .screen = self, .text = "Starting the sound..." };
        try spin.start();
        defer spin.stop();
        return Audio.start(self.ctx, self.svc, url);
    }

    /// The player's equalizer, drawn from `row`.
    fn equalizer(self: *Screen, win: vaxis.Window, row: u16, gains: [core.eq.bands]i32, sel: usize) !void {
        const fa = self.frame.allocator();
        const amber: vaxis.Style = .{ .fg = .{ .rgb = .{ 255, 176, 0 } } };
        var nb: [16]u8 = undefined;
        _ = try self.put(win, row, try std.fmt.allocPrint(fa, "Equalizer  {s}  {s} dB", .{ cmd_play.eq_names[sel], cmd_play.eqDb(&nb, gains[sel]) }), amber);
        for (0..core.eq.bands) |i| {
            const style: vaxis.Style = if (i == sel) amber else dim;
            const col: u16 = @intCast(i * 6);
            if (col + 6 > win.width) break;
            const h: usize = @intCast(gains[i] + core.eq.max_db);
            for (0..6) |j| {
                const y: u16 = row + 1 + @as(u16, @intCast(j));
                if (y < win.height) _ = win.print(&.{.{ .text = cmd_play.eqBars(@min(4, h -| (5 - j) * 4)), .style = style }}, .{ .row_offset = y, .col_offset = col + 2, .wrap = .none });
            }
            var db: [16]u8 = undefined;
            const value = try fa.dupe(u8, cmd_play.eqDb(&db, gains[i]));
            if (row + 7 < win.height) _ = win.print(&.{.{ .text = cmd_play.eq_labels[i], .style = style }}, .{ .row_offset = row + 7, .col_offset = col + 2, .wrap = .none });
            if (row + 8 < win.height) _ = win.print(&.{.{ .text = value, .style = style }}, .{ .row_offset = row + 8, .col_offset = col + 2, .wrap = .none });
        }
        _ = try self.put(win, row + 9, "\u{2190}/\u{2192} band \u{00B7} \u{2191}/\u{2193} level \u{00B7} 0 reset \u{00B7} e/esc done", dim);
    }

    /// The running vibe and what plays in it.
    fn live(self: *Screen, run_: Running) !void {
        const gpa = self.ctx.gpa;
        // A warming vibe has no audio yet and ffmpeg gives up on it, so the
        // sound starts once the playlist says otherwise.
        var audio = Audio{};
        var want_sound = true;
        defer audio.close();
        var playlist = Playlist{ .ctx = self.ctx, .svc = self.svc, .url = run_.url };
        playlist.thread = try std.Thread.spawn(.{}, Playlist.run, .{&playlist});
        defer playlist.stop();
        var gps = Gps{ .ctx = self.ctx, .svc = self.svc };
        gps.thread = try std.Thread.spawn(.{}, Gps.run, .{&gps});
        defer gps.stop();
        var reading = TextInput.init(gpa);
        defer reading.deinit();
        var typing = false;
        var seen: std.ArrayList(tl_mod.Song) = .empty;
        defer {
            for (seen.items) |s| {
                gpa.free(s.title);
                gpa.free(s.artist);
            }
            seen.deinit(gpa);
        }
        var tags: std.ArrayList(tl_mod.SeenTag) = .empty;
        defer tl_mod.freeTags(gpa, &tags);
        var keep = std.heap.ArenaAllocator.init(gpa);
        defer keep.deinit();
        var timeline: ?tl_mod.Timeline = null;
        var heard = tl_mod.Heard{};
        var decision = run_.decision;

        var paused = false;
        var confirm_stop = false;
        var notice: []const u8 = "";
        var ticks: usize = 0;
        var dirty = true;
        var sound = Sound.load(self.ctx);
        var eq_open = false;
        var eq_band: usize = 0;
        var log_open = false;
        var buffering_since: ?usize = null;
        // Leaving waits for requests in flight, which can take seconds on a
        // poor line: the sound stops and the screen says so first.
        defer if (self.quit_app) self.leaving(&audio);
        while (!self.quit_app) {
            gps.paused.store(paused, .release);
            var fresh = false;
            if (playlist.take()) |body| {
                defer gpa.free(body);
                _ = keep.reset(.retain_capacity);
                timeline = tl_mod.parse(keep.allocator(), try keep.allocator().dupe(u8, body)) catch null;
                if (timeline) |t| {
                    // Another vibe than the one kept, started elsewhere: show none.
                    if (t.start_ms) |start| if (decision) |d| {
                        if (!d.isFor(start)) {
                            decision = null;
                        } else if (d.show_start_ms == null) {
                            var arena = std.heap.ArenaAllocator.init(gpa);
                            defer arena.deinit();
                            decision.?.show_start_ms = start;
                            self.keepRunning(arena.allocator(), decision.?);
                        }
                    };
                    try tl_mod.remember(gpa, &seen, t);
                    try tl_mod.rememberTags(gpa, &tags, t);
                }
                fresh = true;
                dirty = true;
            }
            if (want_sound and !paused) if (timeline) |t| if (t.status != .warming_up) {
                want_sound = false;
                audio = try self.startAudio(run_.url);
                heard.restart();
                sound.apply(&audio);
                dirty = true;
            };
            if (!paused and !want_sound) if (timeline) |t| if (t.edge_ms) |edge| {
                if (audio.buffered()) |frames| {
                    const played = if (audio.engine.?.snapshot().audible) |a| a.frame else 0;
                    // `frames` is what is left of the download after `played`.
                    const settled = heard.settled(played + frames, ticks * tick_ms);
                    if (fresh and settled) heard.anchor(edge, played + frames);
                    heard.follow(played);
                } else heard.advance(edge); // No sound to follow.
            };
            if (paused and ticks > 0 and ticks % alive_ticks == 0) {
                var arena = std.heap.ArenaAllocator.init(gpa);
                defer arena.deinit();
                var a = self.api();
                if (self.token(arena.allocator())) |t| {
                    if (!(a.alive(arena.allocator(), t) catch true)) return self.ended(&audio);
                } else |_| {}
            }
            const busy = !paused and (timeline == null or timeline.?.status == .warming_up or
                if (audio.engine) |e| e.snapshot().buffering else false);
            const starved = !paused and if (audio.engine) |e| e.snapshot().buffering else false;
            if (starved and buffering_since == null) {
                buffering_since = ticks;
                self.svc.log.add("Vibe buffering", .{});
            } else if (!starved) if (buffering_since) |since| {
                self.svc.log.add("Vibe buffering over after {d} s", .{(ticks - since) * tick_ms / 1000});
                buffering_since = null;
            };
            // The sound note and the spinner change on their own.
            if (dirty or ticks % 10 == 0 or (busy and ticks % 2 == 0)) {
                dirty = false;
                const win = try self.begin();
                const fa = self.frame.allocator();
                const dj = if (decision) |d| d.djName else "";
                const public: ?bool = if (decision) |d| d.vibe.public else null;
                const head = try clean(fa, try std.fmt.allocPrint(fa, "Vibe{s}{s}{s}", .{
                    if (dj.len > 0) "  DJ " else "",
                    dj,
                    if (public) |p| (if (p) "  Public" else "  Personal") else "",
                }));
                // The languages the DJ speaks follow the heading, as in the app.
                const headed = win.print(&.{.{ .text = head, .style = bold }}, .{ .wrap = .word });
                const spoken: []const []const u8 = if (decision) |d| d.languages else &.{};
                const languages = try fa.alloc(core.models.CloudTag, spoken.len);
                for (spoken, languages) |name, *tag| tag.* = .{ .name = name };
                var row = try self.pills(win, headed.row, headed.col +| 2, languages);
                if (public orelse false) row = try self.put(win, row, licence_note, dim);
                const status: []const u8 = if (paused) "Your vibe is paused" else if (timeline) |t| switch (t.status) {
                    .warming_up => "Your vibe is warming up",
                    .running => if (t.ended) "Your vibe is over" else "Your vibe is on",
                    .finished => "Your vibe is over",
                } else "Waiting for the vibe...";
                var line = try std.fmt.allocPrint(fa, "{s}", .{status});
                if (timeline) |t| {
                    if (t.duration_ms == null) if (t.start_ms) |start| if (heard.shown_ms) |at| {
                        line = try std.fmt.allocPrint(fa, "{s}  {s}", .{ line, try mmss(fa, at - start) });
                    };
                    const note = audio.note();
                    if (!paused and note.len > 0) line = try std.fmt.allocPrint(fa, "{s}  ({s})", .{ line, note });
                }
                if (busy) line = try std.fmt.allocPrint(fa, "{s} {s}", .{ spin_frames[(ticks / 2) % spin_frames.len], line });
                row = try self.put(win, row, line, .{});
                if (timeline) |t| if (t.start_ms) |start| if (t.duration_ms) |total| if (heard.shown_ms) |at| {
                    var bar: [progress_cells * 3]u8 = undefined;
                    const done = std.math.clamp(at - start, 0, total);
                    row = try self.put(win, row, try std.fmt.allocPrint(fa, "Vibe   {s} {s} / {s}", .{ progressBar(&bar, @floatFromInt(done), @floatFromInt(total)), try mmss(fa, done), try mmss(fa, total) }), .{});
                };
                if (!paused) if (audio.buffered()) |frames| {
                    var bar: [buffer_cells * 3]u8 = undefined;
                    const secs = @as(f64, @floatFromInt(frames)) / core.pcm.rate;
                    const shown = try std.fmt.allocPrint(fa, "Buffer {s} {d:.1} s   vol {d}%", .{ bufferBar(&bar, frames), secs, sound.volume });
                    // Amber under 3 s: a short stall of the line is then heard.
                    row = try self.put(win, row, shown, if (frames < 3 * core.pcm.rate) .{ .fg = .{ .rgb = .{ 255, 176, 0 } } } else dim);
                };
                if (heard.shown_ms) |at| {
                    var i = seen.items.len;
                    while (i > 0) {
                        i -= 1;
                        const s = seen.items[i];
                        if (at < s.start_ms or at >= s.end()) continue;
                        row = try self.put(win, row, try std.fmt.allocPrint(fa, "{s}{s}{s}  {s} / {s}", .{ s.title, if (s.artist.len > 0) " - " else "", s.artist, try mmss(fa, at - s.start_ms), try mmss(fa, s.duration_ms) }), bold);
                        break;
                    }
                    if (tl_mod.tagAt(tags.items, at)) |tag| {
                        row = try self.pills(win, row, 0, tag.chips);
                    }
                }
                const gps_line, const drive = blk: {
                    const state = gps.lock();
                    defer gps.unlock();
                    break :blk .{ try state.line(fa), state.progress() };
                };
                row = try self.put(win, row + 1, gps_line, dim);
                if (drive) |d| {
                    var bar: [progress_cells * 3]u8 = undefined;
                    row = try self.put(win, row, try std.fmt.allocPrint(fa, "Trip   {s} {s} \u{2192} {s}  {d:.0} of {d:.0} km, near {s}", .{ progressBar(&bar, d.done_km, d.total_km), core.trip.origin, core.trip.destination, d.done_km, d.total_km, d.near }), .{});
                }
                if (typing) row = try self.input(win, row, "lat lon speed (km/h)", &reading, true);

                // Above the foot, and out of the way of the equalizer and the log.
                if (!typing and !eq_open and !log_open) if (decision) |d| {
                    const above = win.child(.{ .height = win.height -| 4 });
                    var at = row + 1;
                    for (try decisionLines(fa, d), 0..) |text, i| {
                        // A long wish stays on one line and leaves room for the rest.
                        if (i == 0) {
                            if (at < above.height) _ = above.print(&.{.{ .text = try clean(fa, text), .style = .{} }}, .{ .row_offset = at, .wrap = .none });
                            at += 1;
                        } else at = try self.put(above, at, text, .{});
                    }
                };

                if (eq_open) {
                    try self.equalizer(win, row + 1, sound.gains, eq_band);
                } else if (log_open) {
                    const lines = try self.svc.log.tail(fa, 5);
                    var at = row + 2;
                    if (lines.len == 0) at = try self.put(win, at, "The log is empty.", dim);
                    for (lines) |l| at = try self.put(win, at, l, dim);
                }

                const foot = if (confirm_stop) "Stop the vibe? It ends for good and can't be resumed. y/n" else notice;
                _ = try self.put(win, win.height -| 4, foot, dim);
                const help = if (typing) [2][]const u8{ "", "enter send it (empty: GPS off), esc cancel" } else [2][]const u8{
                    try std.fmt.allocPrint(fa, "space {s} \u{00B7} \u{2191}/\u{2193} volume \u{00B7} e eq \u{00B7} o open \u{00B7} l log \u{00B7} q quit", .{if (paused) "resume" else "pause"}),
                    "ctrl+s stop \u{00B7} g drive \u{00B7} f drive speed \u{00B7} t type GPS \u{00B7} esc back",
                };
                for (help, 0..) |text, i| _ = win.print(&.{.{ .text = text, .style = dim }}, .{ .row_offset = win.height -| (2 - @as(u16, @intCast(i))), .wrap = .none });
                try self.end();
            }

            while (try self.loop.tryEvent()) |event| {
                dirty = true;
                switch (event) {
                    .winsize => |ws| try self.resize(ws),
                    .paste => |t| if (typing) try self.typePaste(&reading, t) else gpa.free(t),
                    .key_press => |k| {
                        notice = "";
                        if (k.matches('c', .{ .ctrl = true })) {
                            self.quit_app = true;
                        } else if (confirm_stop) {
                            confirm_stop = false;
                            if (k.matches('y', .{})) return self.stopVibe(&audio);
                        } else if (typing) {
                            if (k.matches(vaxis.Key.escape, .{})) {
                                typing = false;
                            } else if (k.matches(vaxis.Key.enter, .{})) {
                                const state = gps.lock();
                                defer gps.unlock();
                                state.enter(try contents(self.frame.allocator(), &reading));
                                typing = false;
                            } else try typeKey(&reading, k);
                        } else if (eq_open and (k.matches(vaxis.Key.escape, .{}) or k.matches('e', .{}))) {
                            eq_open = false;
                        } else if (eq_open and (k.matches(vaxis.Key.left, .{}) or k.matches(vaxis.Key.right, .{}))) {
                            eq_band = (eq_band + @as(usize, if (k.matches(vaxis.Key.left, .{})) core.eq.bands - 1 else 1)) % core.eq.bands;
                        } else if (k.matches(vaxis.Key.up, .{}) or k.matches(vaxis.Key.down, .{})) {
                            const up = k.matches(vaxis.Key.up, .{});
                            if (eq_open) sound.step(eq_band, if (up) 1 else -1) else sound.volume = if (up) @min(100, sound.volume + 5) else sound.volume -| 5;
                            sound.apply(&audio);
                            sound.save(self.ctx);
                        } else if (eq_open and k.matches('0', .{})) {
                            sound.gains = @splat(0);
                            sound.apply(&audio);
                            sound.save(self.ctx);
                        } else if (k.matches('e', .{})) {
                            eq_open = true;
                        } else if (k.matches('o', .{})) {
                            self.open_source = true;
                            self.leaving(&audio);
                            return;
                        } else if (k.matches('l', .{})) {
                            log_open = !log_open;
                            eq_open = false;
                        } else if (k.matches('g', .{}) or k.matches('f', .{})) {
                            const state = gps.lock();
                            defer gps.unlock();
                            if (k.matches('g', .{})) state.toggleEmulator() else state.nextFactor();
                        } else if (k.matches('q', .{})) {
                            self.quit_app = true;
                        } else if (k.matches('t', .{})) {
                            reading.clearAndFree();
                            typing = true;
                        } else if (k.matches(vaxis.Key.escape, .{})) {
                            self.leaving(&audio);
                            return;
                        } else if (k.matches('s', .{ .ctrl = true })) {
                            confirm_stop = true;
                        } else if (k.matches('p', .{ .ctrl = true }) or k.matches(' ', .{})) {
                            var arena = std.heap.ArenaAllocator.init(gpa);
                            defer arena.deinit();
                            var a = self.api();
                            const t = self.token(arena.allocator()) catch {
                                notice = "Sign in again (run `plastiq login`).";
                                continue;
                            };
                            var spin = Spin{ .screen = self, .text = if (paused) "Resuming..." else "Pausing..." };
                            defer spin.stop();
                            if (!paused) audio.close();
                            try spin.start();
                            if (paused) {
                                const resumed = a.resumeParty(arena.allocator(), t);
                                spin.stop();
                                const lives = resumed catch {
                                    notice = "Could not resume, try again.";
                                    continue;
                                };
                                if (!lives) return self.ended(&audio);
                                paused = false;
                                want_sound = true;
                            } else {
                                paused = true;
                                a.pause(arena.allocator(), t) catch {
                                    notice = "Paused here; the server did not answer.";
                                };
                            }
                        } else if (builtin.os.tag == .windows and k.matches('f', .{ .ctrl = true }) and audio.no_ffmpeg) {
                            var spin = Spin{ .screen = self, .text = "Installing ffmpeg with winget, this can take a few minutes..." };
                            try spin.start();
                            const installed = Audio.install(self.ctx);
                            spin.stop();
                            if (installed) {
                                audio.close();
                                want_sound = true;
                            } else notice = "Could not install ffmpeg. Run: winget install Gyan.FFmpeg";
                        }
                    },
                }
            }
            ticks += 1;
            self.ctx.io.sleep(.fromMilliseconds(tick_ms), .awake) catch {};
        }
    }

    fn leaving(self: *Screen, audio: *Audio) void {
        audio.close();
        self.waiting("Leaving the vibe...", 0) catch {};
    }

    fn stopVibe(self: *Screen, audio: *Audio) !void {
        audio.close();
        var arena = std.heap.ArenaAllocator.init(self.ctx.gpa);
        defer arena.deinit();
        var a = self.api();
        var spin = Spin{ .screen = self, .text = "Stopping your vibe..." };
        defer spin.stop();
        try spin.start();
        const result = if (self.token(arena.allocator())) |t| a.stop(arena.allocator(), t) else |e| e;
        spin.stop();
        result catch |e| return self.problem(arena.allocator(), &a, e);
        try self.message(&.{"Your vibe is over."});
    }

    fn ended(self: *Screen, audio: *Audio) !void {
        audio.close();
        try self.message(&.{"This vibe has ended. Start a new vibe."});
    }
};

/// Runs the Vibe screen until the user leaves it. True when they asked to quit.
pub fn run(ctx: *main.Ctx, svc: *services.Services) !bool {
    var buffer: [4096]u8 = undefined;
    var tty = try vaxis.Tty.init(ctx.io, &buffer);
    defer tty.deinit();
    var env = try ctx.env.clone(ctx.gpa);
    defer env.deinit();
    var vx = try vaxis.init(ctx.io, ctx.gpa, &env, .{});
    defer vx.deinit(ctx.gpa, tty.writer());
    var loop: vaxis.Loop(Event) = .init(ctx.io, &tty, &vx);
    vx.setPasteAllocator(ctx.gpa);
    try loop.start();
    defer loop.stop();
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();
    try vx.enterAltScreen(tty.writer());
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));
    try vx.setBracketedPaste(tty.writer(), true);
    try vx.resize(ctx.gpa, tty.writer(), try tty.getWinsize());

    const vibes_path = try std.fs.path.join(ctx.gpa, &.{ ctx.dirs.state, "vibes.json" });
    defer ctx.gpa.free(vibes_path);
    const running_path = try std.fs.path.join(ctx.gpa, &.{ ctx.dirs.state, "running_vibe.json" });
    defer ctx.gpa.free(running_path);
    var screen = Screen{ .ctx = ctx, .svc = svc, .vx = &vx, .tty = &tty, .loop = &loop, .frame = std.heap.ArenaAllocator.init(ctx.gpa), .vibes_path = vibes_path, .running_path = running_path };
    defer screen.frame.deinit();
    if (!svc.session.signedIn()) {
        try screen.message(&.{"Sign in to start a vibe (run `plastiq login`)."});
    } else try screen.compose();
    return screen.quit_app;
}
