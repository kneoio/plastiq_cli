//! The Vibe screen: tell the DJ a wish, start the vibe, hear it and chat.
const std = @import("std");
const builtin = @import("builtin");
const vaxis = @import("vaxis");
const core = @import("plastiq_core");
const main = @import("main.zig");
const services = @import("services.zig");
const saved_state = @import("saved_state.zig");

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

/// The wished or scripted music, one line per fact.
fn musicLines(arena: Allocator, music: std.json.Value, out: *std.ArrayList([]const u8)) !void {
    if (music != .object) return;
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

/// Holds the chat's websocket: reconnects, and queues what arrives.
const Chat = struct {
    ctx: *main.Ctx,
    svc: *services.Services,
    mutex: Io.Mutex = .init,
    socket: ?*core.ws.Socket = null,
    inbox: std.ArrayList([]u8) = .empty,
    quit: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn run(self: *Chat) void {
        while (!self.quit.load(.acquire)) {
            self.session() catch {};
            var waited: usize = 0;
            while (waited < 40 and !self.quit.load(.acquire)) : (waited += 1) {
                self.ctx.io.sleep(.fromMilliseconds(tick_ms), .awake) catch {};
            }
        }
    }

    fn session(self: *Chat) !void {
        const gpa = self.ctx.gpa;
        const token = (try self.svc.session.accessTokenOwned(gpa)) orelse return;
        defer gpa.free(token);
        const encoded = try core.http.encodeComponent(gpa, token);
        defer gpa.free(encoded);
        const url = try std.fmt.allocPrint(gpa, "{s}/ws/vibe-chat?oidc={s}", .{ self.svc.loaded.effective.jesoos_base, encoded });
        defer gpa.free(url);
        const socket = try core.ws.Socket.connect(gpa, self.ctx.io, self.ctx.env, url, self.svc.loaded.effective.user_agent);
        {
            self.mutex.lockUncancelable(self.ctx.io);
            defer self.mutex.unlock(self.ctx.io);
            if (self.quit.load(.acquire)) {
                socket.destroy();
                return;
            }
            self.socket = socket;
        }
        defer {
            self.mutex.lockUncancelable(self.ctx.io);
            defer self.mutex.unlock(self.ctx.io);
            self.socket = null;
            socket.destroy();
        }
        try socket.send(core.vibe_chat.historyRequest());
        while (!self.quit.load(.acquire)) {
            const text = try socket.receive();
            self.mutex.lockUncancelable(self.ctx.io);
            defer self.mutex.unlock(self.ctx.io);
            self.inbox.append(gpa, text) catch gpa.free(text);
        }
    }

    fn drain(self: *Chat, log: *core.vibe_chat.Log) !bool {
        self.mutex.lockUncancelable(self.ctx.io);
        defer self.mutex.unlock(self.ctx.io);
        const any = self.inbox.items.len > 0;
        for (self.inbox.items) |text| {
            defer self.ctx.gpa.free(text);
            log.apply(text) catch {};
        }
        self.inbox.clearRetainingCapacity();
        return any;
    }

    /// False when there is no connection to send on.
    fn send(self: *Chat, content: []const u8) bool {
        self.mutex.lockUncancelable(self.ctx.io);
        defer self.mutex.unlock(self.ctx.io);
        const s = self.socket orelse return false;
        const request = core.vibe_chat.sendRequest(self.ctx.gpa, content) catch return false;
        defer self.ctx.gpa.free(request);
        s.send(request) catch return false;
        return true;
    }

    fn stop(self: *Chat) void {
        self.quit.store(true, .release);
        {
            self.mutex.lockUncancelable(self.ctx.io);
            defer self.mutex.unlock(self.ctx.io);
            if (self.socket) |s| s.interrupt();
        }
        if (self.thread) |t| t.join();
        for (self.inbox.items) |text| self.ctx.gpa.free(text);
        self.inbox.deinit(self.ctx.gpa);
    }
};

const Field = struct { key: []const u8, input: TextInput };

const Screen = struct {
    ctx: *main.Ctx,
    svc: *services.Services,
    vx: *vaxis.Vaxis,
    tty: *vaxis.Tty,
    loop: *vaxis.Loop(Event),
    /// Holds the current frame's text until the next one is drawn.
    frame: std.heap.ArenaAllocator,
    vibes_path: []const u8,
    /// Set when the user leaves with ctrl+c.
    quit_app: bool = false,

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
            _ = try self.put(win, row + 1, "press enter to go back", dim);
            try self.end();
            switch (try self.loop.nextEvent()) {
                .key_press => |k| {
                    if (k.matches('c', .{ .ctrl = true })) self.quit_app = true;
                    if (self.quit_app or k.matches(vaxis.Key.enter, .{}) or k.matches(vaxis.Key.escape, .{})) return;
                },
                .winsize => |ws| try self.resize(ws),
                .paste => |t| self.ctx.gpa.free(t),
            }
        }
    }

    fn waiting(self: *Screen, text: []const u8) !void {
        const win = try self.begin();
        const row = try self.put(win, 0, "Vibe", bold) + 1;
        _ = try self.put(win, row, text, .{});
        try self.end();
    }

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
        while (!self.quit_app) {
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
            _ = try self.put(win, win.height -| 1, "enter choose, up/down move, ctrl+d delete saved, esc back", dim);
            try self.end();

            switch (try self.loop.nextEvent()) {
                .winsize => |ws| try self.resize(ws),
                .paste => |t| if (focus == first) try self.typePaste(&wish, t) else if (focus == first + 1) try self.typePaste(&name, t) else gpa.free(t),
                .key_press => |k| {
                    if (k.matches('c', .{ .ctrl = true })) {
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
                            try self.startVibe(arena, v);
                        }
                        running = self.isAlive(arena);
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
        const t = self.token(arena) catch return false;
        return a.alive(arena, t) catch false;
    }

    fn rejoin(self: *Screen, arena: Allocator) !void {
        var a = self.api();
        try self.waiting("Going back to your vibe...");
        const t = self.token(arena) catch |e| return self.problem(arena, &a, e);
        const playing = a.play(arena, t) catch |e| return self.problem(arena, &a, e);
        try self.dropKeys();
        try self.live(.{ .url = playing.streamUrl });
    }

    /// Asks the DJ about the wish; an accepted one is shown to start.
    fn ask(self: *Screen, arena: Allocator, text: []const u8) !void {
        var a = self.api();
        try self.waiting("Asking the DJ...");
        const t = self.token(arena) catch |e| return self.problem(arena, &a, e);
        const answer = a.assess(arena, t, text) catch |e| return self.problem(arena, &a, e);
        try self.dropKeys();
        var lines: std.ArrayList([]const u8) = .empty;
        switch (answer.verdict) {
            .allow => {},
            .clarify => {
                try lines.append(arena, "The DJ needs more.");
                try lines.append(arena, answer.reason);
                for (answer.add) |s| try lines.append(arena, try std.fmt.allocPrint(arena, "Add: {s}", .{s}));
                for (answer.remove) |s| try lines.append(arena, try std.fmt.allocPrint(arena, "Take out: {s}", .{s}));
                return self.message(lines.items);
            },
            .reject => {
                try lines.append(arena, "The DJ did not accept the wish.");
                try lines.append(arena, answer.reason);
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
        });
    }

    /// What the DJ made of the wish, with the fields open to change.
    fn review(self: *Screen, arena: Allocator, found: Vibe) !void {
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
        try facts.append(arena, try std.fmt.allocPrint(arena, "Accepted by DJ {s}", .{found.djName}));
        try facts.append(arena, if (found.public) "Public" else "Personal");
        if (found.stream.len > 0) try facts.append(arena, try std.fmt.allocPrint(arena, "Vibe detected: {s}", .{found.stream}));
        if (found.durationMinutes) |m| try facts.append(arena, try std.fmt.allocPrint(arena, "Length: {d} min", .{m}));
        if (found.music) |m| try musicLines(arena, m, &facts);

        // The fields, then the start line.
        var focus: usize = fields.items.len;
        while (!self.quit_app) {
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
            _ = try self.put(win, win.height -| 1, "enter next or start, up/down move, esc back", dim);
            try self.end();

            switch (try self.loop.nextEvent()) {
                .winsize => |ws| try self.resize(ws),
                .paste => |t| if (focus < fields.items.len) try self.typePaste(&fields.items[focus].input, t) else gpa.free(t),
                .key_press => |k| {
                    if (k.matches('c', .{ .ctrl = true })) {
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
                        return self.startVibe(arena, chosen);
                    } else if (focus < fields.items.len) {
                        try typeKey(&fields.items[focus].input, k);
                    }
                },
            }
        }
    }

    fn startVibe(self: *Screen, arena: Allocator, vibe: Vibe) !void {
        var a = self.api();
        try self.waiting("Starting your vibe...");
        const t = self.token(arena) catch |e| return self.problem(arena, &a, e);
        const name = try self.callName(arena);
        const started = a.start(arena, t, .{
            .scriptSlug = vibe.scriptSlug,
            .djId = vibe.djId,
            .variables = vibe.variables,
            .durationMinutes = vibe.durationMinutes,
            .music = vibe.music,
            .userName = if (name.len > 0) name else null,
            .public = if (vibe.public) true else null,
        }) catch |e| return self.problem(arena, &a, e);
        try core.saved_vibes.add(arena, self.ctx.io, self.vibes_path, vibe);
        // The agenda build can take long enough for the token to run out.
        const play_token = self.token(arena) catch |e| return self.problem(arena, &a, e);
        const playing = a.play(arena, play_token) catch |e| return self.problem(arena, &a, e);
        try self.dropKeys();
        try self.live(.{
            .url = playing.streamUrl,
            .dj = if (started.djName.len > 0) started.djName else vibe.djName,
            .public = vibe.public,
            .fit = started.music,
        });
    }

    const Running = struct {
        url: []const u8,
        dj: []const u8 = "",
        public: ?bool = null,
        fit: ?core.party.MusicFit = null,
    };

    /// The running vibe: what plays, and the chat with the DJ.
    fn live(self: *Screen, run_: Running) !void {
        const gpa = self.ctx.gpa;
        var audio = Audio.start(self.ctx, self.svc, run_.url);
        defer audio.close();
        var playlist = Playlist{ .ctx = self.ctx, .svc = self.svc, .url = run_.url };
        playlist.thread = try std.Thread.spawn(.{}, Playlist.run, .{&playlist});
        defer playlist.stop();
        var chat = Chat{ .ctx = self.ctx, .svc = self.svc };
        chat.thread = try std.Thread.spawn(.{}, Chat.run, .{&chat});
        defer chat.stop();
        var log = core.vibe_chat.Log{ .gpa = gpa };
        defer log.deinit();
        var say = TextInput.init(gpa);
        defer say.deinit();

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

        var paused = false;
        var confirm_stop = false;
        var scroll: usize = 0;
        var notice: []const u8 = "";
        var ticks: usize = 0;
        var dirty = true;
        while (!self.quit_app) {
            if (playlist.take()) |body| {
                defer gpa.free(body);
                _ = keep.reset(.retain_capacity);
                timeline = tl_mod.parse(keep.allocator(), try keep.allocator().dupe(u8, body)) catch null;
                if (timeline) |t| {
                    try tl_mod.remember(gpa, &seen, t);
                    try tl_mod.rememberTags(gpa, &tags, t);
                }
                dirty = true;
            }
            if (try chat.drain(&log)) dirty = true;
            if (log.no_party) return self.ended(&audio);
            if (paused and ticks > 0 and ticks % alive_ticks == 0) {
                var arena = std.heap.ArenaAllocator.init(gpa);
                defer arena.deinit();
                var a = self.api();
                if (self.token(arena.allocator())) |t| {
                    if (!(a.alive(arena.allocator(), t) catch true)) return self.ended(&audio);
                } else |_| {}
            }
            // The sound note changes on its own.
            if (dirty or ticks % 10 == 0) {
                dirty = false;
                const win = try self.begin();
                const fa = self.frame.allocator();
                var row = try self.put(win, 0, try std.fmt.allocPrint(fa, "Vibe{s}{s}{s}", .{
                    if (run_.dj.len > 0) "  DJ " else "",
                    run_.dj,
                    if (run_.public) |p| (if (p) "  Public" else "  Personal") else "",
                }), bold);
                const status: []const u8 = if (paused) "Your vibe is paused" else if (timeline) |t| switch (t.status) {
                    .warming_up => "Your vibe is warming up",
                    .running => if (t.ended) "Your vibe is over" else "Your vibe is on",
                    .finished => "Your vibe is over",
                } else "Waiting for the vibe...";
                var line = try std.fmt.allocPrint(fa, "{s}", .{status});
                if (timeline) |t| {
                    if (t.start_ms != null and t.edge_ms != null) line = try std.fmt.allocPrint(fa, "{s}  {s}", .{ line, try mmss(fa, t.edge_ms.? - t.start_ms.?) });
                    if (!paused) line = try std.fmt.allocPrint(fa, "{s}  ({s})", .{ line, audio.note() });
                }
                row = try self.put(win, row, line, .{});
                if (timeline) |t| if (t.edge_ms) |edge| {
                    var i = seen.items.len;
                    while (i > 0) {
                        i -= 1;
                        const s = seen.items[i];
                        if (edge < s.start_ms or edge >= s.end()) continue;
                        row = try self.put(win, row, try std.fmt.allocPrint(fa, "{s}{s}{s}  {s} / {s}", .{ s.title, if (s.artist.len > 0) " - " else "", s.artist, try mmss(fa, edge - s.start_ms), try mmss(fa, s.duration_ms) }), bold);
                        break;
                    }
                    if (tl_mod.tagAt(tags.items, edge)) |tag| {
                        var words: std.ArrayList(u8) = .empty;
                        for ([2][]const []const u8{ tag.genres, tag.labels }) |list| for (list) |g| {
                            try words.print(fa, "[{s}] ", .{g});
                        };
                        if (words.items.len > 0) row = try self.put(win, row, words.items, dim);
                    }
                };
                if (run_.fit) |f| {
                    const total = f.matched + f.fitting + f.unanalysed + f.clashing;
                    if (f.matched < total) row = try self.put(win, row, try std.fmt.allocPrint(fa, "Songs matching your music: {d} of {d}", .{ f.matched, total }), dim);
                }

                const bottom = win.height -| 3;
                if (row < bottom) {
                    const box = win.child(.{ .y_off = @intCast(row), .height = bottom - row, .border = .{ .where = .top } });
                    try self.drawChat(box, &log, &scroll);
                }
                var foot = notice;
                if (log.busy) |b| foot = b;
                if (confirm_stop) foot = "Stop the vibe? It ends for good and can't be resumed. y/n";
                _ = try self.put(win, win.height -| 3, foot, dim);
                _ = try self.input(win, win.height -| 2, "You", &say, true);
                const help = try std.fmt.allocPrint(fa, "enter send, ctrl+p {s}, ctrl+s stop, pgup/pgdn scroll, esc back", .{if (paused) "resume" else "pause"});
                _ = win.print(&.{.{ .text = help, .style = dim }}, .{ .row_offset = win.height -| 1, .wrap = .none });
                try self.end();
            }

            while (try self.loop.tryEvent()) |event| {
                dirty = true;
                switch (event) {
                    .winsize => |ws| try self.resize(ws),
                    .paste => |t| try self.typePaste(&say, t),
                    .key_press => |k| {
                        notice = "";
                        if (k.matches('c', .{ .ctrl = true })) {
                            self.quit_app = true;
                        } else if (confirm_stop) {
                            confirm_stop = false;
                            if (k.matches('y', .{})) return self.stopVibe(&audio);
                        } else if (k.matches(vaxis.Key.escape, .{})) {
                            return;
                        } else if (k.matches('s', .{ .ctrl = true })) {
                            confirm_stop = true;
                        } else if (k.matches('p', .{ .ctrl = true })) {
                            var arena = std.heap.ArenaAllocator.init(gpa);
                            defer arena.deinit();
                            var a = self.api();
                            const t = self.token(arena.allocator()) catch {
                                notice = "Sign in again (run `plastiq login`).";
                                continue;
                            };
                            if (paused) {
                                const lives = a.resumeParty(arena.allocator(), t) catch {
                                    notice = "Could not resume, try again.";
                                    continue;
                                };
                                if (!lives) return self.ended(&audio);
                                paused = false;
                                audio = Audio.start(self.ctx, self.svc, run_.url);
                            } else {
                                paused = true;
                                audio.close();
                                a.pause(arena.allocator(), t) catch {
                                    notice = "Paused here; the server did not answer.";
                                };
                            }
                        } else if (builtin.os.tag == .windows and k.matches('f', .{ .ctrl = true }) and audio.no_ffmpeg) {
                            try self.waiting("Installing ffmpeg with winget, this can take a few minutes...");
                            if (Audio.install(self.ctx)) {
                                audio.close();
                                if (!paused) audio = Audio.start(self.ctx, self.svc, run_.url);
                            } else notice = "Could not install ffmpeg. Run: winget install Gyan.FFmpeg";
                        } else if (k.matches(vaxis.Key.page_up, .{})) {
                            scroll += 5;
                        } else if (k.matches(vaxis.Key.page_down, .{})) {
                            scroll -|= 5;
                        } else if (k.matches(vaxis.Key.enter, .{})) {
                            var arena = std.heap.ArenaAllocator.init(gpa);
                            defer arena.deinit();
                            const text = try contents(arena.allocator(), &say);
                            if (text.len == 0) continue;
                            if (chat.send(text)) {
                                say.clearRetainingCapacity();
                                scroll = 0;
                            } else notice = "The chat is not connected yet.";
                        } else try typeKey(&say, k);
                    },
                }
            }
            ticks += 1;
            self.ctx.io.sleep(.fromMilliseconds(tick_ms), .awake) catch {};
        }
    }

    /// The newest messages at the bottom; `scroll` counts lines up from there.
    fn drawChat(self: *Screen, box: vaxis.Window, log: *const core.vibe_chat.Log, scroll: *usize) !void {
        if (box.width == 0 or box.height == 0) return;
        const fa = self.frame.allocator();
        var lines: std.ArrayList(struct { text: []const u8, style: vaxis.Style }) = .empty;
        for (log.messages.items) |m| {
            const who: []const u8 = switch (m.who) {
                .user => "You: ",
                .dj => "DJ: ",
                .system => "",
                .problem => "Problem: ",
            };
            var body = try clean(fa, m.text);
            if (m.who == .dj) body = try std.mem.replaceOwned(u8, fa, body, "**", "");
            const text = try std.mem.concat(fa, u8, &.{ who, body });
            const style: vaxis.Style = if (m.who == .user) dim else .{};
            var parts = std.mem.splitScalar(u8, text, '\n');
            while (parts.next()) |part| {
                var rest = part;
                while (true) {
                    const cut = wrapAt(box, rest, box.width);
                    try lines.append(fa, .{ .text = rest[0..cut], .style = style });
                    rest = std.mem.trimStart(u8, rest[cut..], " ");
                    if (rest.len == 0) break;
                }
            }
        }
        const height: usize = box.height;
        scroll.* = @min(scroll.*, lines.items.len -| height);
        const last = lines.items.len - scroll.*;
        const from = last -| height;
        for (lines.items[from..last], 0..) |l, i| {
            _ = box.print(&.{.{ .text = l.text, .style = l.style }}, .{ .row_offset = @intCast(i), .wrap = .none });
        }
    }

    fn stopVibe(self: *Screen, audio: *Audio) !void {
        audio.close();
        var arena = std.heap.ArenaAllocator.init(self.ctx.gpa);
        defer arena.deinit();
        var a = self.api();
        try self.waiting("Stopping your vibe...");
        const t = self.token(arena.allocator()) catch |e| return self.problem(arena.allocator(), &a, e);
        a.stop(arena.allocator(), t) catch |e| return self.problem(arena.allocator(), &a, e);
        try self.message(&.{"Your vibe is over."});
    }

    fn ended(self: *Screen, audio: *Audio) !void {
        audio.close();
        try self.message(&.{"This vibe has ended. Start a new vibe."});
    }
};

/// How many bytes of `text` fit in `width` cells, broken at a space when there is one.
fn wrapAt(win: vaxis.Window, text: []const u8, width: u16) usize {
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    var used: usize = 0;
    var space: usize = 0;
    var at: usize = 0;
    while (it.nextCodepointSlice()) |cp| {
        used += win.gwidth(cp);
        if (used > width) {
            if (cp[0] == ' ') return at;
            if (space > 0) return space;
            return if (at > 0) at else cp.len;
        }
        if (cp[0] == ' ') space = at;
        at += cp.len;
    }
    return text.len;
}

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
    var screen = Screen{ .ctx = ctx, .svc = svc, .vx = &vx, .tty = &tty, .loop = &loop, .frame = std.heap.ArenaAllocator.init(ctx.gpa), .vibes_path = vibes_path };
    defer screen.frame.deinit();
    if (!svc.session.signedIn()) {
        try screen.message(&.{"Sign in to start a vibe (run `plastiq login`)."});
    } else try screen.compose();
    return screen.quit_app;
}
